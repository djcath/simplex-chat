{-# LANGUAGE CPP #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE MultiWayIf #-}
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
    lockOwnHistoryMirrored,
    unlockOwnHistory,
    showMirror,
    hideMirror,
    openItems,
    decoyItems,
    setPeerDecoyEnd,
    deleteDuressKeyMessage,
    setPeerDecisionPending,
    getVaultItems,
    getMsgItemTimes,
    decoyHistory,
    getDuressAlertContactIds,
    getUnlockedDuressChats,
    clearUnlockSent,
    fitVault,
  )
where

import Control.Monad (forM, forM_)
import Crypto.Random (getRandomBytes)
import qualified Data.Aeson as J
import qualified Data.Aeson.TH as JQ
import Data.ByteArray (ScrubbedBytes)
import qualified Data.ByteArray as BA
import Data.ByteString (ByteString)
import qualified Data.ByteString as B
import qualified Data.ByteString.Base64 as B64
import qualified Data.ByteString.Lazy as LB
import Data.Int (Int64)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Time.Clock (UTCTime, addUTCTime, getCurrentTime)
import Simplex.Chat.Duress (DuressError, DuressKeyPair (..), SealedVaults (..), VaultKey, WrappedVaultKeys (..), maxVaultContent, openLocal, resealVault, sealLocal, vaultKeyBytes, vaultKeyFromBytes)
import Simplex.Chat.Duress.Decoy (DecoyLine (..))
import Simplex.Chat.Messages (CIStatus (..), RcvMessage (..), SndCIStatusProgress (..))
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
    unlockSent :: Bool,
    unlockSentAt :: Maybe UTCTime,
    -- | the contact's unlock had no code word: this user decides how to answer it
    peerDecisionPending :: Bool,
    -- | the time up to which the contact's made-up history has lines
    peerDecoyEnd :: Maybe UTCTime,
    -- | the contact is under duress: this user's chat shows the made-up history
    mirrorActive :: Bool,
    mirrorKey :: Maybe VaultKey,
    mirrorVault :: Maybe ByteString,
    realLocal :: Maybe ByteString
  }

data OwnVaults = OwnVaults
  { wrappedKeys :: WrappedVaultKeys,
    sealedVaults :: SealedVaults
  }

-- | A chat item as it is kept in a vault: the stored columns, so that a restored item reads as it did.
-- Edit history, reactions and message records are not kept. A file is kept only with its content,
-- when it is small enough (fileData); other files of a locked chat are deleted.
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
    timedTTL :: Maybe Int,
    timedDeleteAt :: Maybe UTCTime,
    itemDeleted :: Bool,
    itemDeletedTs :: Maybe UTCTime,
    itemLive :: Maybe Bool,
    quotedSharedMsgId :: Maybe B64UrlByteString,
    quotedSentAt :: Maybe UTCTime,
    quotedContent :: Maybe Text,
    quotedSent :: Maybe Bool,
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
    fileInline :: Maybe Text,
    fileData :: Maybe B64UrlByteString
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
          peer_alert, peer_decoy, peer_decoy_open, wrapped_vault_keys, vault_a, vault_b, session_key, unlock_sent, unlock_sent_at,
          peer_decision_pending, peer_decoy_end, mirror_active, mirror_key, mirror_vault, real_local
        FROM contact_duress
        WHERE user_id = ? AND contact_id = ?
      |]
      (userId, contactId)
  where
    toContactDuress :: (Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe Text, Maybe Text, Maybe (Binary ByteString)) :. (BoolInt, Maybe (Binary ByteString), Maybe Text, Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), BoolInt, Maybe UTCTime) :. (BoolInt, Maybe UTCTime, BoolInt, Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString)) -> ContactDuress
    toContactDuress ((ownPub, ownPriv, peerPub, setup_, setupPending_, pending) :. (BI peerAlert, decoy_, decoyOpen_, wrapped, vaultA, vaultB, sessKey, BI unlockSent, unlockSentAt) :. (BI peerDecisionPending, peerDecoyEnd, BI mirrorActive, mirrorKey_, mirrorVault_, realLocal_)) =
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
          unlockSent,
          unlockSentAt,
          peerDecisionPending,
          peerDecoyEnd,
          mirrorActive,
          mirrorKey = vaultKeyFromBytes =<< bin mirrorKey_,
          mirrorVault = bin mirrorVault_,
          realLocal = bin realLocal_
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
  updateContactDuress db user ct "wrapped_vault_keys = ?, vault_a = ?, vault_b = ?, session_key = ?, unlock_sent = 0, unlock_sent_at = NULL" (Binary w, Binary a, Binary b, Binary $ vaultKeyBytes key)

-- | Nothing locks the chat; Just opens a session with the key the contact returned.
setOwnSession :: DB.Connection -> User -> Contact -> SealedVaults -> Maybe VaultKey -> IO ()
setOwnSession db user ct (SealedVaults a b) key_ =
  updateContactDuress db user ct "vault_a = ?, vault_b = ?, session_key = ?, unlock_sent = 0, unlock_sent_at = NULL" (Binary a, Binary b, Binary . vaultKeyBytes <$> key_)

setUnlockSent :: DB.Connection -> User -> Contact -> IO ()
setUnlockSent db user ct = do
  currentTs <- getCurrentTime
  updateContactDuress db user ct "unlock_sent = ?, unlock_sent_at = ?" (BI True, currentTs)

-- | An unlock that waited too long for the contact's key is sent again with the next message.
clearUnlockSent :: DB.Connection -> User -> Contact -> IO ()
clearUnlockSent db user ct = updateContactDuress db user ct "unlock_sent = ?, unlock_sent_at = NULL" (Only $ BI False)

setPeerPendingUnlock :: DB.Connection -> User -> Contact -> WrappedVaultKeys -> IO ()
setPeerPendingUnlock db user ct (WrappedVaultKeys w) =
  updateContactDuress db user ct "peer_pending_unlock = ?" (Only $ Binary w)

-- | An alert stays until cleared.
setPeerUnlockAnswered :: DB.Connection -> User -> Contact -> DuressSetup -> Bool -> IO ()
setPeerUnlockAnswered db user ct setup alert =
  updateContactDuress db user ct "peer_pending_unlock = NULL, peer_decision_pending = 0, peer_setup = ?, peer_alert = ?" (encodeJSON setup, BI alert)

setPeerDecoy :: DB.Connection -> User -> Contact -> ByteString -> IO ()
setPeerDecoy db user ct decoy = do
  currentTs <- getCurrentTime
  updateContactDuress db user ct "peer_decoy = ?, peer_decoy_end = ?" (Binary decoy, currentTs)

deleteDuressKeyMessage :: DB.Connection -> RcvMessage -> IO ()
deleteDuressKeyMessage db RcvMessage {msgId} = DB.execute db "DELETE FROM messages WHERE message_id = ?" (Only msgId)

setPeerDecoyEnd :: DB.Connection -> User -> Contact -> UTCTime -> IO ()
setPeerDecoyEnd db user ct t = updateContactDuress db user ct "peer_decoy_end = ?" (Only t)

setPeerDecisionPending :: DB.Connection -> User -> Contact -> Bool -> IO ()
setPeerDecisionPending db user ct pending = updateContactDuress db user ct "peer_decision_pending = ?" (Only $ BI pending)

-- | The contact's decoy as this user's side of the chat shows it, while they are under duress.
setPeerDecoyOpen :: DB.Connection -> User -> Contact -> [DecoyLine] -> IO ()
setPeerDecoyOpen db user ct ls = updateContactDuress db user ct "peer_decoy_open = ?" (Only $ encodeJSON ls)

clearPeerAlert :: DB.Connection -> User -> Contact -> IO ()
clearPeerAlert db user ct = updateContactDuress db user ct "peer_alert = ?, peer_decoy_open = NULL" (Only $ BI False)

-- | Deleting the private key destroys both of the contact's vaults for good: nothing can unwrap their keys.
burnPeerDuress :: DB.Connection -> User -> Contact -> IO ()
burnPeerDuress db user ct =
  updateContactDuress db user ct "own_public_key = NULL, own_private_key = NULL, peer_setup = NULL, peer_setup_pending = NULL, peer_pending_unlock = NULL, peer_decoy = NULL, peer_decoy_open = NULL, peer_alert = ?" (Only $ BI False)

-- | Ends a session in one transaction: the chat's newest items that fit go into the vault the session
-- key opens, then all of them leave the database. A message received meanwhile cannot be deleted
-- without being considered. vaultFile gives a file's record with its content, or Nothing to drop it.
-- Returns the items as they were, whose files the caller deletes once this is stored.
lockOwnHistory :: DB.Connection -> User -> Contact -> VaultKey -> SealedVaults -> (VaultFile -> Maybe VaultFile) -> IO (Either DuressError [VaultItem])
lockOwnHistory db user ct key vaults vaultFile = do
  items <- getVaultItems db user ct
  resealVault key (vaultContent vaultFile items) vaults >>= \case
    Left e -> pure $ Left e
    Right vaults' -> do
      deleteChatItems db user ct
      setOwnSession db user ct vaults' Nothing
      pure $ Right items

-- | As lockOwnHistory while the chat shows the contact's made-up history: that is kept in mirror_vault,
-- and this user's own items, kept in real_local, go into the session's vault.
lockOwnHistoryMirrored :: DB.Connection -> User -> Contact -> VaultKey -> SealedVaults -> (VaultFile -> Maybe VaultFile) -> VaultKey -> [VaultItem] -> IO (Either DuressError ())
lockOwnHistoryMirrored db user ct key vaults vaultFile mKey real = do
  shown <- getVaultItems db user ct
  vaults_ <- resealVault key (vaultContent vaultFile real) vaults
  mirror_ <- sealItems mKey shown
  case (,) <$> vaults_ <*> mirror_ of
    Left e -> pure $ Left e
    Right (vaults', mirror) -> do
      deleteChatItems db user ct
      setOwnSession db user ct vaults' Nothing
      setMirror db user ct True mKey (Just mirror) Nothing
      pure $ Right ()

vaultContent :: (VaultFile -> Maybe VaultFile) -> [VaultItem] -> ByteString
vaultContent vaultFile = LB.toStrict . J.encode . fitVault . map (\i@VaultItem {file} -> i {file = vaultFile =<< file})

deleteChatItems :: DB.Connection -> User -> Contact -> IO ()
deleteChatItems db user ct = deleteContactCIs db user ct >> deleteUntaggedItems db user ct

-- | As deleteChatItems, keeping the message being received, whose item is created after the switch.
deleteShownItems :: DB.Connection -> User -> Contact -> Maybe Int64 -> IO ()
deleteShownItems db user@User {userId} ct@Contact {contactId} = \case
  Nothing -> deleteChatItems db user ct
  Just msgId -> do
    DB.execute
      db
      "DELETE FROM messages WHERE message_id != ? AND connection_id IN (SELECT connection_id FROM connections WHERE user_id = ? AND contact_id = ?)"
      (msgId, userId, contactId)
    DB.execute db "DELETE FROM chat_item_reactions WHERE contact_id = ?" (Only contactId)
    DB.execute db "DELETE FROM chat_items WHERE user_id = ? AND contact_id = ? AND item_content_tag != 'chatBanner'" (userId, contactId)
    deleteUntaggedItems db user ct

-- | The contact unlocked under duress: this user's chat shows the made-up history, with its new lines,
-- until the contact unlocks with a code word. This user's own items are kept in real_local while it is
-- shown; while this user's own chat is locked, nothing is shown, and the made-up history waits in mirror_vault.
showMirror :: DB.Connection -> User -> Contact -> Maybe Int64 -> [VaultItem] -> IO (Either DuressError ())
showMirror db user ct keepMsgId newItems =
  getContactDuress db user ct >>= \case
    Nothing -> pure $ Right ()
    Just ContactDuress {ownVaults, sessionKey, mirrorActive, mirrorKey, mirrorVault, realLocal} -> do
      mKey <- maybe newLocalKey pure mirrorKey
      let shown = isNothing ownVaults || isJust sessionKey
          prior = fromMaybe [] $ openItems mKey =<< mirrorVault
      if
        | mirrorActive && shown -> Right <$> mapM_ (restoreVaultItem db user ct) newItems
        | mirrorActive -> sealItems mKey (prior <> newItems) >>= mapM (\mv -> setMirror db user ct True mKey (Just mv) realLocal)
        | shown -> do
            real <- getVaultItems db user ct
            sealItems mKey real >>= mapM (\rl -> do
              deleteShownItems db user ct keepMsgId
              mapM_ (restoreVaultItem db user ct) (prior <> newItems)
              setMirror db user ct True mKey Nothing (Just rl))
        | otherwise -> sealItems mKey (prior <> newItems) >>= mapM (\mv -> setMirror db user ct True mKey (Just mv) Nothing)

-- | The contact unlocked with a code word: this user's own items come back, and the made-up history,
-- with the messages of the duress session, waits in mirror_vault for the next time.
hideMirror :: DB.Connection -> User -> Contact -> Maybe Int64 -> IO (Either DuressError ())
hideMirror db user ct keepMsgId =
  getContactDuress db user ct >>= \case
    Just ContactDuress {ownVaults, sessionKey, mirrorActive = True, mirrorKey = Just mKey, mirrorVault, realLocal}
      | isNothing ownVaults || isJust sessionKey -> do
          shown <- getVaultItems db user ct
          sealItems mKey shown >>= mapM (\mv -> do
            deleteShownItems db user ct keepMsgId
            mapM_ (restoreVaultItem db user ct) (fromMaybe [] $ openItems mKey =<< realLocal)
            setMirror db user ct False mKey (Just mv) Nothing)
      | otherwise -> Right <$> setMirror db user ct False mKey mirrorVault Nothing
    _ -> pure $ Right ()

setMirror :: DB.Connection -> User -> Contact -> Bool -> VaultKey -> Maybe ByteString -> Maybe ByteString -> IO ()
setMirror db user ct active mKey mv rl =
  updateContactDuress db user ct "mirror_active = ?, mirror_key = ?, mirror_vault = ?, real_local = ?" (BI active, Binary $ vaultKeyBytes mKey, Binary <$> mv, Binary <$> rl)

sealItems :: VaultKey -> [VaultItem] -> IO (Either DuressError ByteString)
sealItems k = sealLocal k . LB.toStrict . J.encode

openItems :: VaultKey -> ByteString -> Maybe [VaultItem]
openItems k b = J.decodeStrict =<< openLocal k b

newLocalKey :: IO VaultKey
newLocalKey = fromMaybe (error "vault key length") . vaultKeyFromBytes <$> getRandomBytes 32

-- | The newest items whose encoding fits a vault, oldest first. An item that does not fit with its file
-- is kept without it; the first item that does not fit at all ends the history.
fitVault :: [VaultItem] -> [VaultItem]
fitVault = go (maxVaultContent - 2) [] . reverse
  where
    go _ acc [] = acc
    go room acc (i : is)
      | size i <= room = go (room - size i) (i : acc) is
      | Just i' <- withoutFile i, size i' <= room = go (room - size i') (i' : acc) is
      | otherwise = acc
    size i = fromIntegral (LB.length $ J.encode i) + 1
    withoutFile i@VaultItem {file = Just _} = Just i {file = Nothing}
    withoutFile _ = Nothing

-- | Restores the items of whichever vault the returned key opened, except disappearing messages whose
-- time has passed. restoreFile writes a kept file back and gives its record. Items received while the
-- chat was locked stay, and restored items sort before them by their original creation time.
-- False when the vault does not decode: the chat stays locked, so the next lock does not overwrite it.
-- extra are the new made-up lines the contact sent with the key, none with the real key. While the
-- contact is under duress, the restored items are kept in real_local and the made-up history is shown.
unlockOwnHistory :: DB.Connection -> User -> Contact -> VaultKey -> SealedVaults -> ByteString -> (VaultFile -> IO (Maybe VaultFile)) -> [VaultItem] -> IO Bool
unlockOwnHistory db user ct key vaults history restoreFile extra = do
  now <- getCurrentTime
  case if B.null history then Just [] else J.decodeStrict history of
    Nothing -> pure False
    Just items -> do
      restored <- forM (filter (\VaultItem {timedDeleteAt} -> maybe True (> now) timedDeleteAt) items <> extra) $ \i@VaultItem {file} -> do
        file' <- maybe (pure Nothing) restoreFile file
        pure i {file = file'}
      getContactDuress db user ct >>= \case
        Just ContactDuress {mirrorActive = True, mirrorKey = Just mKey, mirrorVault} ->
          sealItems mKey restored >>= \case
            Right rl -> do
              mapM_ (restoreVaultItem db user ct) (fromMaybe [] $ openItems mKey =<< mirrorVault)
              setMirror db user ct True mKey Nothing (Just rl)
            Left _ -> mapM_ (restoreVaultItem db user ct) restored
        _ -> mapM_ (restoreVaultItem db user ct) restored
      setOwnSession db user ct vaults (Just key)
      pure True

getVaultItems :: DB.Connection -> User -> Contact -> IO [VaultItem]
getVaultItems db User {userId} Contact {contactId} =
  map toVaultItem
    <$> DB.query
      db
      [sql|
        SELECT i.item_sent, i.item_ts, i.item_content, i.item_text, i.item_status, i.item_content_tag, i.msg_content_tag,
          i.shared_msg_id, i.item_edited, i.item_viewed, i.has_link, i.created_at, i.updated_at,
          i.timed_ttl, i.timed_delete_at, i.item_deleted, i.item_deleted_ts, i.item_live,
          i.quoted_shared_msg_id, i.quoted_sent_at, i.quoted_content, i.quoted_sent,
          f.file_name, f.file_path, f.file_size, f.chunk_size, f.ci_file_status, f.file_crypto_key, f.file_crypto_nonce,
          f.protocol, f.file_type, f.file_inline
        FROM chat_items i
        LEFT JOIN files f ON f.chat_item_id = i.chat_item_id
        WHERE i.user_id = ? AND i.contact_id = ? AND (i.item_content_tag IS NULL OR i.item_content_tag != 'chatBanner')
        ORDER BY i.created_at ASC, i.chat_item_id ASC
      |]
      (userId, contactId)
  where
    toVaultItem :: (BoolInt, UTCTime, Text, Text, Text, Maybe Text, Maybe Text, Maybe (Binary ByteString), Maybe BoolInt, BoolInt) :. (BoolInt, UTCTime, UTCTime) :. (Maybe Int, Maybe UTCTime, BoolInt, Maybe UTCTime, Maybe BoolInt) :. (Maybe (Binary ByteString), Maybe UTCTime, Maybe Text, Maybe BoolInt) :. (Maybe Text, Maybe Text, Maybe Int64, Maybe Int64, Maybe Text, Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe Text, Maybe Text, Maybe Text) -> VaultItem
    toVaultItem ((BI sent, itemTs, itemContent, itemText, itemStatus, itemContentTag, msgContentTag, sharedMsgId_, edited_, BI viewed) :. (BI hasLink, createdAt, updatedAt) :. (timedTTL, timedDeleteAt, BI itemDeleted, itemDeletedTs, live_) :. (quotedId_, quotedSentAt, quotedContent, quotedSent_) :. (fileName_, filePath, fileSize_, chunkSize_, fileStatus, cryptoKey_, cryptoNonce_, protocol_, fileType_, fileInline)) =
      VaultItem
        { sent,
          itemTs,
          itemContent,
          itemText,
          itemStatus,
          itemContentTag,
          msgContentTag,
          sharedMsgId = b64 <$> sharedMsgId_,
          edited = unBI <$> edited_,
          viewed,
          hasLink,
          createdAt,
          updatedAt,
          timedTTL,
          timedDeleteAt,
          itemDeleted,
          itemDeletedTs,
          itemLive = unBI <$> live_,
          quotedSharedMsgId = b64 <$> quotedId_,
          quotedSentAt,
          quotedContent,
          quotedSent = unBI <$> quotedSent_,
          file = case (fileName_, fileSize_, chunkSize_, protocol_, fileType_) of
            (Just fileName, Just fileSize, Just chunkSize, Just fileProtocol, Just fileType) ->
              Just VaultFile {fileName, filePath, fileSize, chunkSize, fileStatus, cryptoKey = b64 <$> cryptoKey_, cryptoNonce = b64 <$> cryptoNonce_, fileProtocol, fileType, fileInline, fileData = Nothing}
            _ -> Nothing
        }
    b64 (Binary b) = B64UrlByteString b
    unBI (BI b) = b

-- | deleteContactCIs keeps items without a content tag; a vaulted chat must keep none of its items.
deleteUntaggedItems :: DB.Connection -> User -> Contact -> IO ()
deleteUntaggedItems db User {userId} Contact {contactId} =
  DB.execute db "DELETE FROM chat_items WHERE user_id = ? AND contact_id = ? AND item_content_tag IS NULL" (userId, contactId)

restoreVaultItem :: DB.Connection -> User -> Contact -> VaultItem -> IO ()
restoreVaultItem db User {userId} Contact {contactId} VaultItem {sent, itemTs, itemContent, itemText, itemStatus, itemContentTag, msgContentTag, sharedMsgId, edited, viewed, hasLink, createdAt, updatedAt, timedTTL, timedDeleteAt, itemDeleted, itemDeletedTs, itemLive, quotedSharedMsgId, quotedSentAt, quotedContent, quotedSent, file} = do
  DB.execute
    db
    [sql|
      INSERT INTO chat_items (
        user_id, contact_id, item_sent, item_ts, item_content, item_text, item_status, item_content_tag, msg_content_tag,
        shared_msg_id, item_edited, item_viewed, has_link, created_at, updated_at,
        timed_ttl, timed_delete_at, item_deleted, item_deleted_ts, item_live,
        quoted_shared_msg_id, quoted_sent_at, quoted_content, quoted_sent
      ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
    |]
    ( (userId, contactId, BI sent, itemTs, itemContent, itemText, itemStatus, itemContentTag, msgContentTag)
        :. (bin <$> sharedMsgId, BI <$> edited, BI viewed, BI hasLink, createdAt, updatedAt)
        :. (timedTTL, timedDeleteAt, BI itemDeleted, itemDeletedTs, BI <$> itemLive)
        :. (bin <$> quotedSharedMsgId, quotedSentAt, quotedContent, BI <$> quotedSent)
    )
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
decoyHistory ls = LB.toStrict . J.encode <$> decoyItems ls

decoyItems :: [DecoyLine] -> IO [VaultItem]
decoyItems = mapM toItem
  where
    toItem DecoyLine {decoySent, decoyText, decoyTs} = do
      -- as real shared message IDs: base64 of 12 random bytes
      sharedId <- B64.encode <$> getRandomBytes 12
      -- as real items: a received message is stored a moment after it was sent and read later,
      -- a sent one is updated when its receipt arrives
      [d1, d2] <- map fromIntegral . B.unpack <$> getRandomBytes 2
      let createdAt = if decoySent then decoyTs else addUTCTime (0.2 + d1 / 64) decoyTs
          updatedAt = addUTCTime (1 + d2 * 2) createdAt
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
            viewed = True,
            hasLink = False,
            createdAt,
            updatedAt,
            timedTTL = Nothing,
            timedDeleteAt = Nothing,
            itemDeleted = False,
            itemDeletedTs = Nothing,
            itemLive = Nothing,
            quotedSharedMsgId = Nothing,
            quotedSentAt = Nothing,
            quotedContent = Nothing,
            quotedSent = Nothing,
            file = Nothing
          }
    stored :: MsgDirectionI d => CIContent d -> CIStatus d -> (Text, Text, Text)
    stored c st = (encodeJSON $ dbJsonCIContent c, toCIContentTag c, safeDecodeUtf8 $ strEncode st)

getDuressAlertContactIds :: DB.Connection -> User -> IO [Int64]
getDuressAlertContactIds db User {userId} =
  map fromOnly <$> DB.query db "SELECT contact_id FROM contact_duress WHERE user_id = ? AND peer_alert = 1" (Only userId)

-- | The unlocked chats of every user, hidden ones too.
getUnlockedDuressChats :: DB.Connection -> IO [(Int64, Int64)]
getUnlockedDuressChats db =
  DB.query_ db "SELECT user_id, contact_id FROM contact_duress WHERE session_key IS NOT NULL"
