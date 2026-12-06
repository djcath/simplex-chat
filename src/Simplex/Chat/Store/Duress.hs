{-# LANGUAGE CPP #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE TypeOperators #-}

module Simplex.Chat.Store.Duress
  ( ContactDuress (..),
    OwnVaults (..),
    VaultItem (..),
    VaultFile (..),
    getContactDuress,
    setOwnDuressKeys,
    setPeerDuressSetup,
    setPeerSetupPending,
    setOwnVaults,
    setOwnSession,
    setUnlockSent,
    setPeerPendingUnlock,
    setPeerUnlockAnswered,
    setPeerDecoy,
    setPeerDecoyOpen,
    clearPeerAlert,
    burnPeerDuress,
    lockOwnHistory,
    unlockOwnHistory,
    getVaultItems,
    getMsgItemTimes,
    decoyHistory,
    getDuressAlertContactIds,
    getUnlockedDuressContactIds,
  )
where

import Control.Monad (forM_)
import Crypto.Random (getRandomBytes)
import qualified Data.Aeson as J
import qualified Data.Aeson.TH as JQ
import Data.ByteArray (ScrubbedBytes)
import qualified Data.ByteArray as BA
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as LB
import Data.Int (Int64)
import Data.Text (Text)
import Data.Time.Clock (UTCTime, getCurrentTime)
import Simplex.Chat.Duress (DuressError, DuressKeyPair (..), SealedVaults (..), VaultKey, WrappedVaultKeys (..), resealVault, vaultKeyBytes, vaultKeyFromBytes)
import Simplex.Chat.Duress.Decoy (DecoyLine (..))
import Simplex.Chat.Messages (CIStatus (..), SndCIStatusProgress (..))
import Simplex.Chat.Messages.CIContent (CIContent (..), MsgDirectionI, dbJsonCIContent, toCIContentTag)
import Simplex.Chat.Protocol (DuressSetup, MsgContent (..), MsgContentTag (..))
import Simplex.Chat.Store.Messages (deleteContactCIs)
import Simplex.Chat.Store.Shared (insertedRowId)
import Simplex.Chat.Types (B64UrlByteString (..), Contact (..), User (..))
import Simplex.Messaging.Agent.Protocol (MsgReceiptStatus (..))
import Simplex.Messaging.Agent.Store.DB (Binary (..), BoolInt (..))
import Simplex.Messaging.Encoding.String (StrEncoding (..))
import qualified Simplex.Messaging.Agent.Store.DB as DB
import Simplex.Messaging.Parsers (defaultJSON)
import Simplex.Messaging.Util (decodeJSON, encodeJSON, maybeFirstRow, safeDecodeUtf8)
#if defined(dbPostgres)
import Database.PostgreSQL.Simple (Only (..), Query, ToRow, (:.) (..))
import Database.PostgreSQL.Simple.SqlQQ (sql)
#else
import Database.SQLite.Simple (Only (..), Query, ToRow, (:.) (..))
import Database.SQLite.Simple.QQ (sql)
#endif

-- | Duress state of one direct chat. The own* fields serve the contact's unlocks of their chat;
-- ownVaults and sessionKey are this user's chat, whose keys only the contact can return.
data ContactDuress = ContactDuress
  { ownKeys :: Maybe DuressKeyPair,
    peerPublicKey :: Maybe ByteString,
    peerSetup :: Maybe DuressSetup,
    -- | a later setup from the contact, applied only when this user accepts it in person
    peerSetupPending :: Maybe DuressSetup,
    peerPendingUnlock :: Maybe WrappedVaultKeys,
    peerAlert :: Bool,
    peerDecoy :: Maybe ByteString,
    peerDecoyOpen :: Maybe [DecoyLine],
    ownVaults :: Maybe OwnVaults,
    sessionKey :: Maybe VaultKey,
    unlockSent :: Bool
  }

data OwnVaults = OwnVaults
  { wrappedKeys :: WrappedVaultKeys,
    sealedVaults :: SealedVaults
  }

-- | A chat item as it is kept in a vault: the stored columns, so that a restored item reads as it did.
-- Edit history, reactions and message records are not kept; an attached file keeps its record,
-- with the random name and the key it was sealed with on lock (lockDuressChat), so it can be
-- read again only through the vault that holds that key.
data VaultItem = VaultItem
  { sent :: Bool,
    itemTs :: UTCTime,
    itemContent :: Text,
    itemText :: Text,
    itemStatus :: Text,
    itemContentTag :: Maybe Text,
    msgContentTag :: Maybe Text,
    sharedMsgId :: Maybe B64UrlByteString,
    edited :: Maybe Bool,
    viewed :: Bool,
    hasLink :: Bool,
    createdAt :: UTCTime,
    updatedAt :: UTCTime,
    file :: Maybe VaultFile
  }

data VaultFile = VaultFile
  { fileName :: Text,
    filePath :: Maybe Text,
    fileSize :: Int64,
    chunkSize :: Int64,
    fileStatus :: Maybe Text,
    cryptoKey :: Maybe B64UrlByteString,
    cryptoNonce :: Maybe B64UrlByteString,
    fileProtocol :: Text,
    fileType :: Text,
    fileInline :: Maybe Text
  }

$(JQ.deriveJSON defaultJSON ''VaultFile)

$(JQ.deriveJSON defaultJSON ''VaultItem)

getContactDuress :: DB.Connection -> User -> Contact -> IO (Maybe ContactDuress)
getContactDuress db User {userId} Contact {contactId} =
  maybeFirstRow toContactDuress $
    DB.query
      db
      [sql|
        SELECT own_public_key, own_private_key, peer_public_key, peer_setup, peer_setup_pending, peer_pending_unlock,
          peer_alert, peer_decoy, peer_decoy_open, wrapped_vault_keys, vault_a, vault_b, session_key, unlock_sent
        FROM contact_duress
        WHERE user_id = ? AND contact_id = ?
      |]
      (userId, contactId)
  where
    toContactDuress :: (Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe Text, Maybe Text, Maybe (Binary ByteString)) :. (BoolInt, Maybe (Binary ByteString), Maybe Text, Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), BoolInt) -> ContactDuress
    toContactDuress ((ownPub, ownPriv, peerPub, setup_, setupPending_, pending) :. (BI peerAlert, decoy_, decoyOpen_, wrapped, vaultA, vaultB, sessKey, BI unlockSent)) =
      ContactDuress
        { ownKeys = DuressKeyPair <$> bin ownPub <*> (BA.convert <$> bin ownPriv :: Maybe ScrubbedBytes),
          peerPublicKey = bin peerPub,
          peerSetup = decodeJSON =<< setup_,
          peerSetupPending = decodeJSON =<< setupPending_,
          peerPendingUnlock = WrappedVaultKeys <$> bin pending,
          peerAlert,
          peerDecoy = bin decoy_,
          peerDecoyOpen = decodeJSON =<< decoyOpen_,
          ownVaults = OwnVaults <$> (WrappedVaultKeys <$> bin wrapped) <*> (SealedVaults <$> bin vaultA <*> bin vaultB),
          sessionKey = vaultKeyFromBytes =<< bin sessKey,
          unlockSent
        }
    bin = fmap (\(Binary b) -> b)

ensureContactDuress :: DB.Connection -> User -> Contact -> IO ()
ensureContactDuress db User {userId} Contact {contactId} = do
  currentTs <- getCurrentTime
  DB.execute
    db
    [sql|
      INSERT INTO contact_duress (user_id, contact_id, created_at, updated_at) VALUES (?,?,?,?)
      ON CONFLICT (contact_id) DO NOTHING
    |]
    (userId, contactId, currentTs, currentTs)

updateContactDuress :: ToRow q => DB.Connection -> User -> Contact -> Query -> q -> IO ()
updateContactDuress db user@User {userId} ct@Contact {contactId} setColumns params = do
  ensureContactDuress db user ct
  currentTs <- getCurrentTime
  DB.execute db ("UPDATE contact_duress SET " <> setColumns <> ", updated_at = ? WHERE user_id = ? AND contact_id = ?") (params :. (currentTs, userId, contactId))

setOwnDuressKeys :: DB.Connection -> User -> Contact -> DuressKeyPair -> IO ()
setOwnDuressKeys db user ct DuressKeyPair {duressPublicKey, duressSecretKey} =
  updateContactDuress db user ct "own_public_key = ?, own_private_key = ?" (Binary duressPublicKey, Binary (BA.convert duressSecretKey :: ByteString))

setPeerDuressSetup :: DB.Connection -> User -> Contact -> ByteString -> DuressSetup -> IO ()
setPeerDuressSetup db user ct peerPub setup =
  updateContactDuress db user ct "peer_public_key = ?, peer_setup = ?, peer_setup_pending = NULL, peer_alert = ?" (Binary peerPub, encodeJSON setup, BI False)

setPeerSetupPending :: DB.Connection -> User -> Contact -> DuressSetup -> IO ()
setPeerSetupPending db user ct setup = updateContactDuress db user ct "peer_setup_pending = ?" (Only $ encodeJSON setup)

-- | The chat starts unlocked: sessionKey is the real key, the only one this device ever holds outside a session.
setOwnVaults :: DB.Connection -> User -> Contact -> OwnVaults -> VaultKey -> IO ()
setOwnVaults db user ct OwnVaults {wrappedKeys = WrappedVaultKeys w, sealedVaults = SealedVaults a b} key =
  updateContactDuress db user ct "wrapped_vault_keys = ?, vault_a = ?, vault_b = ?, session_key = ?, unlock_sent = 0" (Binary w, Binary a, Binary b, Binary $ vaultKeyBytes key)

-- | Nothing locks the chat; Just opens a session with the key the contact returned.
setOwnSession :: DB.Connection -> User -> Contact -> SealedVaults -> Maybe VaultKey -> IO ()
setOwnSession db user ct (SealedVaults a b) key_ =
  updateContactDuress db user ct "vault_a = ?, vault_b = ?, session_key = ?, unlock_sent = 0" (Binary a, Binary b, Binary . vaultKeyBytes <$> key_)

setUnlockSent :: DB.Connection -> User -> Contact -> IO ()
setUnlockSent db user ct = updateContactDuress db user ct "unlock_sent = ?" (Only $ BI True)

setPeerPendingUnlock :: DB.Connection -> User -> Contact -> WrappedVaultKeys -> IO ()
setPeerPendingUnlock db user ct (WrappedVaultKeys w) =
  updateContactDuress db user ct "peer_pending_unlock = ?" (Only $ Binary w)

-- | The contact's consumed clear phrase is removed from the stored setup; an alert stays until cleared.
setPeerUnlockAnswered :: DB.Connection -> User -> Contact -> DuressSetup -> Bool -> IO ()
setPeerUnlockAnswered db user ct setup alert =
  updateContactDuress db user ct "peer_pending_unlock = NULL, peer_setup = ?, peer_alert = ?" (encodeJSON setup, BI alert)

setPeerDecoy :: DB.Connection -> User -> Contact -> ByteString -> IO ()
setPeerDecoy db user ct decoy = updateContactDuress db user ct "peer_decoy = ?" (Only $ Binary decoy)

-- | The contact's decoy as this user's side of the chat shows it, while they are under duress.
setPeerDecoyOpen :: DB.Connection -> User -> Contact -> [DecoyLine] -> IO ()
setPeerDecoyOpen db user ct ls = updateContactDuress db user ct "peer_decoy_open = ?" (Only $ encodeJSON ls)

clearPeerAlert :: DB.Connection -> User -> Contact -> IO ()
clearPeerAlert db user ct = updateContactDuress db user ct "peer_alert = ?, peer_decoy_open = NULL" (Only $ BI False)

-- | Deleting the private key destroys both of the contact's vaults for good: nothing can unwrap their keys.
burnPeerDuress :: DB.Connection -> User -> Contact -> IO ()
burnPeerDuress db user ct =
  updateContactDuress db user ct "own_public_key = NULL, own_private_key = NULL, peer_setup = NULL, peer_setup_pending = NULL, peer_pending_unlock = NULL, peer_decoy = NULL, peer_decoy_open = NULL, peer_alert = ?" (Only $ BI False)

-- | Ends a session in one transaction: the chat's items go into the vault the session key opens,
-- then leave the database. A message received meanwhile cannot be deleted without being kept.
-- sealedFile replaces the record of each file sealed on disk for this lock.
lockOwnHistory :: DB.Connection -> User -> Contact -> VaultKey -> SealedVaults -> (VaultFile -> VaultFile) -> IO (Either DuressError ())
lockOwnHistory db user ct key vaults sealedFile = do
  items <- map (\i@VaultItem {file} -> i {file = sealedFile <$> file}) <$> getVaultItems db user ct
  resealVault key (LB.toStrict $ J.encode items) vaults >>= \case
    Left e -> pure $ Left e
    Right vaults' -> do
      deleteContactCIs db user ct
      deleteUntaggedItems db user ct
      setOwnSession db user ct vaults' Nothing
      pure $ Right ()

-- | Restores the items of whichever vault the returned key opened. Items received while the chat
-- was locked stay, and restored items sort before them by their original creation time.
unlockOwnHistory :: DB.Connection -> User -> Contact -> VaultKey -> SealedVaults -> ByteString -> IO ()
unlockOwnHistory db user ct key vaults history = do
  let items = if B.null history then [] else maybe [] id (J.decodeStrict history)
  forM_ items $ restoreVaultItem db user ct
  setOwnSession db user ct vaults (Just key)

getVaultItems :: DB.Connection -> User -> Contact -> IO [VaultItem]
getVaultItems db User {userId} Contact {contactId} =
  map toVaultItem
    <$> DB.query
      db
      [sql|
        SELECT i.item_sent, i.item_ts, i.item_content, i.item_text, i.item_status, i.item_content_tag, i.msg_content_tag,
          i.shared_msg_id, i.item_edited, i.item_viewed, i.has_link, i.created_at, i.updated_at,
          f.file_name, f.file_path, f.file_size, f.chunk_size, f.ci_file_status, f.file_crypto_key, f.file_crypto_nonce,
          f.protocol, f.file_type, f.file_inline
        FROM chat_items i
        LEFT JOIN files f ON f.chat_item_id = i.chat_item_id
        WHERE i.user_id = ? AND i.contact_id = ? AND (i.item_content_tag IS NULL OR i.item_content_tag != 'chatBanner')
        ORDER BY i.created_at ASC, i.chat_item_id ASC
      |]
      (userId, contactId)
  where
    toVaultItem :: (BoolInt, UTCTime, Text, Text, Text, Maybe Text, Maybe Text, Maybe (Binary ByteString), Maybe BoolInt, BoolInt) :. (BoolInt, UTCTime, UTCTime) :. (Maybe Text, Maybe Text, Maybe Int64, Maybe Int64, Maybe Text, Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe Text, Maybe Text, Maybe Text) -> VaultItem
    toVaultItem ((BI sent, itemTs, itemContent, itemText, itemStatus, itemContentTag, msgContentTag, sharedMsgId_, edited_, BI viewed) :. (BI hasLink, createdAt, updatedAt) :. (fileName_, filePath, fileSize_, chunkSize_, fileStatus, cryptoKey_, cryptoNonce_, protocol_, fileType_, fileInline)) =
      VaultItem
        { sent,
          itemTs,
          itemContent,
          itemText,
          itemStatus,
          itemContentTag,
          msgContentTag,
          sharedMsgId = b64 <$> sharedMsgId_,
          edited = (\(BI b) -> b) <$> edited_,
          viewed,
          hasLink,
          createdAt,
          updatedAt,
          file = case (fileName_, fileSize_, chunkSize_, protocol_, fileType_) of
            (Just fileName, Just fileSize, Just chunkSize, Just fileProtocol, Just fileType) ->
              Just VaultFile {fileName, filePath, fileSize, chunkSize, fileStatus, cryptoKey = b64 <$> cryptoKey_, cryptoNonce = b64 <$> cryptoNonce_, fileProtocol, fileType, fileInline}
            _ -> Nothing
        }
    b64 (Binary b) = B64UrlByteString b

-- | deleteContactCIs keeps items without a content tag; a vaulted chat must keep none of its items.
deleteUntaggedItems :: DB.Connection -> User -> Contact -> IO ()
deleteUntaggedItems db User {userId} Contact {contactId} =
  DB.execute db "DELETE FROM chat_items WHERE user_id = ? AND contact_id = ? AND item_content_tag IS NULL" (userId, contactId)

restoreVaultItem :: DB.Connection -> User -> Contact -> VaultItem -> IO ()
restoreVaultItem db User {userId} Contact {contactId} VaultItem {sent, itemTs, itemContent, itemText, itemStatus, itemContentTag, msgContentTag, sharedMsgId, edited, viewed, hasLink, createdAt, updatedAt, file} = do
  DB.execute
    db
    [sql|
      INSERT INTO chat_items (
        user_id, contact_id, item_sent, item_ts, item_content, item_text, item_status, item_content_tag, msg_content_tag,
        shared_msg_id, item_edited, item_viewed, has_link, created_at, updated_at
      ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
    |]
    ((userId, contactId, BI sent, itemTs, itemContent, itemText, itemStatus, itemContentTag, msgContentTag) :. (bin <$> sharedMsgId, BI <$> edited, BI viewed, BI hasLink, createdAt, updatedAt))
  forM_ file $ \VaultFile {fileName, filePath, fileSize, chunkSize, fileStatus, cryptoKey, cryptoNonce, fileProtocol, fileType, fileInline} -> do
    itemId <- insertedRowId db
    DB.execute
      db
      [sql|
        INSERT INTO files (
          user_id, contact_id, chat_item_id, file_name, file_path, file_size, chunk_size, ci_file_status,
          file_crypto_key, file_crypto_nonce, protocol, file_type, file_inline, created_at, updated_at
        ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
      |]
      ((userId, contactId, itemId, fileName, filePath, fileSize, chunkSize, fileStatus) :. (bin <$> cryptoKey, bin <$> cryptoNonce, fileProtocol, fileType, fileInline, createdAt, updatedAt))
  where
    bin (B64UrlByteString b) = Binary b

-- | Times of the chat's message items, which the decoy's activity follows.
getMsgItemTimes :: DB.Connection -> User -> Contact -> IO [UTCTime]
getMsgItemTimes db User {userId} Contact {contactId} =
  map fromOnly
    <$> DB.query db "SELECT item_ts FROM chat_items WHERE user_id = ? AND contact_id = ? AND msg_content_tag IS NOT NULL" (userId, contactId)

-- | Decoy lines in the stored form of delivered and read text messages, each with a fresh shared
-- message ID as real items have, so the decoy's items read like the chat's own.
decoyHistory :: [DecoyLine] -> IO ByteString
decoyHistory ls = LB.toStrict . J.encode <$> mapM toItem ls
  where
    toItem DecoyLine {decoySent, decoyText, decoyTs} = do
      sharedId <- getRandomBytes 24
      let mc = MCText decoyText
          (itemContent, itemContentTag, itemStatus)
            | decoySent = stored (CISndMsgContent mc) (CISSndRcvd MROk SSPComplete)
            | otherwise = stored (CIRcvMsgContent mc) CISRcvRead
      pure
        VaultItem
          { sent = decoySent,
            itemTs = decoyTs,
            itemContent,
            itemText = decoyText,
            itemStatus,
            itemContentTag = Just itemContentTag,
            msgContentTag = Just $ safeDecodeUtf8 $ strEncode MCText_,
            sharedMsgId = Just $ B64UrlByteString sharedId,
            edited = Nothing,
            viewed = decoySent,
            hasLink = False,
            createdAt = decoyTs,
            updatedAt = decoyTs,
            file = Nothing
          }
    stored :: MsgDirectionI d => CIContent d -> CIStatus d -> (Text, Text, Text)
    stored c st = (encodeJSON $ dbJsonCIContent c, toCIContentTag c, safeDecodeUtf8 $ strEncode st)

getDuressAlertContactIds :: DB.Connection -> User -> IO [Int64]
getDuressAlertContactIds db User {userId} =
  map fromOnly <$> DB.query db "SELECT contact_id FROM contact_duress WHERE user_id = ? AND peer_alert = 1" (Only userId)

getUnlockedDuressContactIds :: DB.Connection -> User -> IO [Int64]
getUnlockedDuressContactIds db User {userId} =
  map fromOnly <$> DB.query db "SELECT contact_id FROM contact_duress WHERE user_id = ? AND session_key IS NOT NULL" (Only userId)
