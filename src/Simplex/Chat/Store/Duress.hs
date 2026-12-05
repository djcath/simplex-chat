{-# LANGUAGE CPP #-}
{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE TypeOperators #-}

module Simplex.Chat.Store.Duress
  ( ContactDuress (..),
    OwnVaults (..),
    getContactDuress,
    setOwnDuressKeys,
    setPeerDuressSetup,
    setPeerSetupPending,
    setOwnVaults,
    setOwnSession,
    setUnlockSent,
    setPeerPendingUnlock,
    setPeerUnlockAnswered,
    clearPeerAlert,
    burnPeerDuress,
  )
where

import Data.ByteArray (ScrubbedBytes)
import qualified Data.ByteArray as BA
import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Time.Clock (getCurrentTime)
import Simplex.Chat.Duress (DuressKeyPair (..), SealedVaults (..), VaultKey, WrappedVaultKeys (..), vaultKeyBytes, vaultKeyFromBytes)
import Simplex.Chat.Protocol (DuressSetup)
import Simplex.Chat.Types (Contact (..), User (..))
import Simplex.Messaging.Agent.Store.DB (Binary (..), BoolInt (..))
import qualified Simplex.Messaging.Agent.Store.DB as DB
import Simplex.Messaging.Util (decodeJSON, encodeJSON, maybeFirstRow)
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
    ownVaults :: Maybe OwnVaults,
    sessionKey :: Maybe VaultKey,
    unlockSent :: Bool
  }

data OwnVaults = OwnVaults
  { wrappedKeys :: WrappedVaultKeys,
    sealedVaults :: SealedVaults
  }

getContactDuress :: DB.Connection -> User -> Contact -> IO (Maybe ContactDuress)
getContactDuress db User {userId} Contact {contactId} =
  maybeFirstRow toContactDuress $
    DB.query
      db
      [sql|
        SELECT own_public_key, own_private_key, peer_public_key, peer_setup, peer_setup_pending, peer_pending_unlock,
          peer_alert, wrapped_vault_keys, vault_a, vault_b, session_key, unlock_sent
        FROM contact_duress
        WHERE user_id = ? AND contact_id = ?
      |]
      (userId, contactId)
  where
    toContactDuress :: (Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe Text, Maybe Text, Maybe (Binary ByteString)) :. (BoolInt, Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), Maybe (Binary ByteString), BoolInt) -> ContactDuress
    toContactDuress ((ownPub, ownPriv, peerPub, setup_, setupPending_, pending) :. (BI peerAlert, wrapped, vaultA, vaultB, sessKey, BI unlockSent)) =
      ContactDuress
        { ownKeys = DuressKeyPair <$> bin ownPub <*> (BA.convert <$> bin ownPriv :: Maybe ScrubbedBytes),
          peerPublicKey = bin peerPub,
          peerSetup = decodeJSON =<< setup_,
          peerSetupPending = decodeJSON =<< setupPending_,
          peerPendingUnlock = WrappedVaultKeys <$> bin pending,
          peerAlert,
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

clearPeerAlert :: DB.Connection -> User -> Contact -> IO ()
clearPeerAlert db user ct = updateContactDuress db user ct "peer_alert = ?" (Only $ BI False)

-- | Deleting the private key destroys both of the contact's vaults for good: nothing can unwrap their keys.
burnPeerDuress :: DB.Connection -> User -> Contact -> IO ()
burnPeerDuress db user ct =
  updateContactDuress db user ct "own_public_key = NULL, own_private_key = NULL, peer_setup = NULL, peer_setup_pending = NULL, peer_pending_unlock = NULL, peer_alert = ?" (Only $ BI False)
