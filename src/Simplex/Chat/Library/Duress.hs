{-# LANGUAGE DuplicateRecordFields #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}

-- | Duress code words in direct chats: setup, per-session lock and unlock, and the contact's answer.
--
-- Threat model and data flow: plans/2026-12-05-duress-code-words.md. Every outcome of an unlock
-- looks the same on the owner's device: it sends the same events, receives a 32-byte key and
-- shows whichever vault that key opens. Only the contact's device learns the outcome.
module Simplex.Chat.Library.Duress
  ( setDuressPhrases,
    receiveDuressSetup,
    acceptDuressSetup,
    sendDuressUnlockIfLocked,
    receiveDuressUnlock,
    answerDuressUnlock,
    receiveDuressKey,
    lockDuressChat,
    receiveDuressDecoy,
    getDuressDecoy,
    getDuressInfo,
    lockAllDuressChats,
  )
where

import Control.Logger.Simple (logError)
import Control.Monad (forM_, unless, void, when)
import Control.Monad.Except (runExceptT)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Reader (asks)
import qualified Control.Exception as E
import Crypto.Random (getRandomBytes)
import qualified Data.Aeson as J
import Data.ByteString (ByteString)
import qualified Data.ByteString.Base64.URL as B64
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as LB
import Data.List (find)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, mapMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time.Clock (getCurrentTime)
import qualified Simplex.Chat.Duress as D
import Simplex.Chat.Duress.Decoy (DecoyLine, decoySeedLen, generateDecoy, mirrorDecoy)
import Simplex.Chat.Controller
import Simplex.Chat.Library.Internal (chatStoreCxt, sendDirectContactMessage)
import Simplex.Chat.Protocol
import Simplex.Chat.Store.Direct (getContact)
import Simplex.Chat.Store.Duress
import Simplex.Chat.Types
import Simplex.Chat.Util (encryptFile)
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Crypto.File (CryptoFileArgs (..))
import qualified Simplex.Messaging.Crypto.File as CF
import System.Directory (removeFile, renameFile)
import System.FilePath ((</>))
import UnliftIO.STM (atomically)
import Simplex.Messaging.Compression (compress1, limitDecompress1)
import Simplex.Messaging.Encoding (smpDecode, smpEncode)
import Simplex.Messaging.Util (catchAllErrors, safeDecodeUtf8, tshow)

-- | Hashes the user's phrases, sends them to the contact and keeps no copy. The contact must be
-- verified: the setup trusts the connection not to be intercepted.
setDuressPhrases :: User -> Contact -> [Text] -> Text -> CM ()
setDuressPhrases user ct clear duress = do
  unless (isJust $ contactSecurityCode ct) $ throwCmdError "verify the contact's security code before setting duress phrases"
  record <- liftIO (D.newPhraseRecord clear duress) >>= either (throwCmdError . show) pure
  d_ <- withStore' $ \db -> getContactDuress db user ct
  kp <- maybe (liftIO D.newDuressKeyPair) pure (ownKeys =<< d_)
  void $ sendDirectContactMessage user ct $ XDuressSetup $ duressSetup (D.duressPublicKey kp) record
  withStore' $ \db -> setOwnDuressKeys db user ct kp
  createOwnVaults user ct

-- | The first setup applies at once. A later one waits for this user to accept it in person:
-- whoever holds the contact's phone could otherwise replace their phrases with ones they know.
receiveDuressSetup :: User -> Contact -> DuressSetup -> CM ()
receiveDuressSetup user ct setup = do
  d_ <- withStore' $ \db -> getContactDuress db user ct
  case peerSetup =<< d_ of
    Nothing -> do
      applyPeerSetup user ct d_ setup
      toView $ CEvtContactDuressSetup user ct
    Just _ -> do
      withStore' $ \db -> setPeerSetupPending db user ct setup
      toView $ CEvtContactDuressChanged user ct

acceptDuressSetup :: User -> Contact -> CM ()
acceptDuressSetup user ct = do
  d_ <- withStore' $ \db -> getContactDuress db user ct
  case peerSetupPending =<< d_ of
    Just setup -> applyPeerSetup user ct d_ setup
    Nothing -> throwCmdError "no new duress phrases to accept"

applyPeerSetup :: User -> Contact -> Maybe ContactDuress -> DuressSetup -> CM ()
applyPeerSetup user ct d_ setup@DuressSetup {publicKey = B64UrlByteString peerPub} = do
  withStore' $ \db -> setPeerDuressSetup db user ct peerPub setup
  -- keys wrapped to a previous key of the contact can no longer be returned: the vaults are made again
  let keyChanged = maybe False (\d -> peerPublicKey d /= Just peerPub && isJust (ownVaults d)) d_
  createOwnVaults_ keyChanged user ct

createOwnVaults :: User -> Contact -> CM ()
createOwnVaults = createOwnVaults_ False

-- | Needs both setups: the contact's key, to wrap to, and this user's own, so that the contact can check
-- phrases. The decoy vault is filled now, the only time this device holds its key, and the contact gets
-- the decoy sealed under that key, to show its owner what this user's screen shows under duress.
createOwnVaults_ :: Bool -> User -> Contact -> CM ()
createOwnVaults_ replace user ct =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownKeys = Just _, peerPublicKey = Just peerPub, ownVaults}
      | replace || isNothing ownVaults -> do
          keys@D.VaultKeys {realKey, decoyKey} <- liftIO D.newVaultKeys
          ls <- decoyFor user ct
          decoy <- liftIO $ decoyHistory ls
          sealed <- liftIO (D.sealVaults keys "" decoy) >>= duressE
          wrapped <- liftIO (D.wrapVaultKeys peerPub keys) >>= duressE
          copy <- liftIO (D.sealDecoyCopy decoyKey $ decoyCopy ls) >>= duressE
          withStore' $ \db -> setOwnVaults db user ct OwnVaults {wrappedKeys = wrapped, sealedVaults = sealed} realKey
          void $ sendDirectContactMessage user ct $ XDuressDecoy $ B64UrlByteString copy
    _ -> pure ()

-- | Generated small talk shaped like the chat so far: about as many lines (12 to 300), at the times
-- of day the chat is active, within the chat's lifetime (a decoy older than the contact would give
-- itself away, and a new contact gets little or none). The seed is used once and not kept.
decoyFor :: User -> Contact -> CM [DecoyLine]
decoyFor user ct@Contact {createdAt} = do
  times <- withStore' $ \db -> getMsgItemTimes db user ct
  now <- liftIO getCurrentTime
  seed <- liftIO $ getRandomBytes decoySeedLen
  let since = minimum $ createdAt : times
      count = max 12 $ min 300 $ length times
  pure $ generateDecoy seed times since now count

-- | The compressed decoy, its oldest lines dropped until it fits one message.
decoyCopy :: [DecoyLine] -> ByteString
decoyCopy ls
  | B.length copy <= maxDecoyCopyLength || null ls = copy
  | otherwise = decoyCopy $ drop (max 1 $ length ls `div` 4) ls
  where
    copy = smpEncode $ compress1 $ LB.toStrict $ J.encode ls

maxDecoyCopyLength :: Int
maxDecoyCopyLength = 8192

-- | Sent before the first content message of a session; the contact checks the phrase in that message.
sendDuressUnlockIfLocked :: User -> Contact -> CM ()
sendDuressUnlockIfLocked user ct =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownVaults = Just OwnVaults {wrappedKeys = D.WrappedVaultKeys w}, sessionKey = Nothing, unlockSent = False} -> do
      void $ sendDirectContactMessage user ct $ XDuressUnlock $ B64UrlByteString w
      withStore' $ \db -> setUnlockSent db user ct
    _ -> pure ()

receiveDuressUnlock :: User -> Contact -> B64UrlByteString -> CM ()
receiveDuressUnlock user ct (B64UrlByteString w) =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownKeys = Just _, peerSetup = Just _} -> withStore' $ \db -> setPeerPendingUnlock db user ct $ D.WrappedVaultKeys w
    _ -> logError "x.duress.unlock without duress setup"

-- | Runs on the first content message after the contact's unlock. Every outcome sends a key.
answerDuressUnlock :: User -> Contact -> MsgContainer -> CM ()
answerDuressUnlock user ct MsgContainer {content} =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownKeys = Just kp, peerSetup = Just setup@DuressSetup {publicKey = B64UrlByteString peerPub}, peerPendingUnlock = Just wrapped, peerDecoy} ->
      case D.answerUnlock kp (duressPhraseRecord setup) wrapped (msgContentText content) of
        Left e -> do
          withStore' $ \db -> setPeerUnlockAnswered db user ct setup True
          toView $ CEvtContactDuressAlert user ct []
          logError $ "duress unlock: " <> tshow e
        Right D.UnlockAnswer {returnedKey, duressAlert, remainingPhrases} -> do
          void $ sendDirectContactMessage user ct $ XDuressKey $ B64UrlByteString $ D.vaultKeyBytes returnedKey
          withStore' $ \db -> setPeerUnlockAnswered db user ct (duressSetup peerPub remainingPhrases) duressAlert
          when duressAlert $ do
            let ls = maybe [] (mirrorDecoy . openPeerDecoy returnedKey) peerDecoy
            withStore' $ \db -> setPeerDecoyOpen db user ct ls
            toView $ CEvtContactDuressAlert user ct ls
    _ -> pure ()

receiveDuressKey :: User -> Contact -> B64UrlByteString -> CM ()
receiveDuressKey user ct (B64UrlByteString k) =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownVaults = Just OwnVaults {sealedVaults}, sessionKey = Nothing, unlockSent = True} ->
      case D.vaultKeyFromBytes k of
        Just vKey | Just history <- D.openVault vKey sealedVaults -> do
          withStore' $ \db -> unlockOwnHistory db user ct vKey sealedVaults history
          toView $ CEvtDuressChatUnlocked user ct
        _ -> logError "x.duress.key opens no vault"
    _ -> logError "x.duress.key without a pending unlock"

-- | Moves the chat's items into the vault this session opened and drops the session key.
-- Their files are sealed first; an original is removed only once the lock is stored.
lockDuressChat :: User -> Contact -> CM ()
lockDuressChat user ct =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownVaults = Just OwnVaults {sealedVaults}, sessionKey = Just vKey} -> do
      sealed <- sealChatFiles user ct
      withStore' (\db -> lockOwnHistory db user ct vKey sealedVaults (sealedFileRecord sealed)) >>= \case
        Left e -> liftIO (mapM_ undoSealFile sealed) >> duressE (Left e)
        Right () -> do
          liftIO $ mapM_ finishSealFile sealed
          toView $ CEvtDuressChatLocked user ct
    _ -> pure ()

-- | A file of a locked chat, moved to a random name in the files folder and encrypted with a
-- new key that only the vault holds, so neither its name nor its content stays readable.
data SealedFile = SealedFile
  { storedPath :: Text,
    sealedName :: Text,
    originalPath :: FilePath,
    sealedPath :: FilePath,
    newArgs :: Maybe CryptoFileArgs
  }

-- | Seals the complete files of the chat's items, when the apps keep files in a files folder.
-- A file that was encrypted locally keeps its key and is only renamed.
sealChatFiles :: User -> Contact -> CM [SealedFile]
sealChatFiles user ct =
  chatReadVar filesFolder >>= \case
    Nothing -> pure []
    Just folder -> do
      files <- withStore' $ \db -> mapMaybe (\VaultItem {file} -> file) <$> getVaultItems db user ct
      g <- asks random
      catMaybes <$> mapM (sealFile folder g) files
  where
    sealFile folder g VaultFile {filePath = Just storedPath, fileStatus, cryptoKey}
      | fileStatus `elem` [Just "snd_complete", Just "rcv_complete"] = do
          let originalPath = folder </> T.unpack storedPath
          sealedName <- liftIO $ safeDecodeUtf8 . B64.encodeUnpadded <$> getRandomBytes 18
          let sealedPath = folder </> T.unpack sealedName
          newArgs <- if isJust cryptoKey then pure Nothing else Just <$> atomically (CF.randomArgs g)
          r <- liftIO $ E.try $ case newArgs of
            Nothing -> renameFile originalPath sealedPath
            Just cfArgs -> runExceptT (encryptFile originalPath sealedPath cfArgs) >>= either (E.throwIO . userError) pure
          case r of
            Left (e :: E.SomeException) -> do
              logError $ "duress: file not sealed: " <> tshow e
              liftIO $ when (isJust newArgs) $ void (E.try @E.SomeException $ removeFile sealedPath)
              pure Nothing
            Right () -> pure $ Just SealedFile {storedPath, sealedName, originalPath, sealedPath, newArgs}
    sealFile _ _ _ = pure Nothing

sealedFileRecord :: [SealedFile] -> VaultFile -> VaultFile
sealedFileRecord sealed f@VaultFile {fileName, filePath, fileSize, chunkSize, fileStatus, cryptoKey, cryptoNonce, fileProtocol, fileType, fileInline} =
  case find (\SealedFile {storedPath} -> filePath == Just storedPath) sealed of
    Nothing -> f
    Just SealedFile {sealedName, newArgs} ->
      VaultFile
        { fileName,
          filePath = Just sealedName,
          fileSize,
          chunkSize,
          fileStatus,
          cryptoKey = maybe cryptoKey (\CFArgs {fileKey} -> Just $ B64UrlByteString $ C.unSbKey fileKey) newArgs,
          cryptoNonce = maybe cryptoNonce (\CFArgs {fileNonce} -> Just $ B64UrlByteString $ C.unCbNonce fileNonce) newArgs,
          fileProtocol,
          fileType,
          fileInline
        }

undoSealFile :: SealedFile -> IO ()
undoSealFile SealedFile {originalPath, sealedPath, newArgs} =
  void $ E.try @E.SomeException $ case newArgs of
    Nothing -> renameFile sealedPath originalPath
    Just _ -> removeFile sealedPath

finishSealFile :: SealedFile -> IO ()
finishSealFile SealedFile {originalPath, newArgs} =
  forM_ newArgs $ \_ -> void $ E.try @E.SomeException $ removeFile originalPath

-- | A wrong key (the clear phrase returns the real one) or a damaged copy opens nothing.
openPeerDecoy :: D.VaultKey -> ByteString -> [DecoyLine]
openPeerDecoy vKey blob = fromMaybe [] $ do
  compressed <- D.openDecoyCopy vKey blob
  json <- either (const Nothing) Just $ limitDecompress1 maxDecoyLength =<< smpDecode compressed
  J.decodeStrict json
  where
    maxDecoyLength = 1024 * 1024

receiveDuressDecoy :: User -> Contact -> B64UrlByteString -> CM ()
receiveDuressDecoy user ct (B64UrlByteString decoy) = withStore' $ \db -> setPeerDecoy db user ct decoy

getDuressDecoy :: User -> Contact -> CM [DecoyLine]
getDuressDecoy user ct = maybe [] (fromMaybe [] . peerDecoyOpen) <$> withStore' (\db -> getContactDuress db user ct)

getDuressInfo :: User -> Contact -> CM DuressInfo
getDuressInfo user ct = toInfo <$> withStore' (\db -> getContactDuress db user ct)
  where
    toInfo = \case
      Nothing -> DuressInfo False False False False False False
      Just ContactDuress {ownKeys, peerSetup, peerSetupPending, peerAlert, ownVaults, sessionKey} ->
        DuressInfo
          { ownPhrasesSet = isJust ownKeys,
            contactPhrasesSet = isJust peerSetup,
            contactPhrasesChanged = isJust peerSetupPending,
            contactAlert = peerAlert,
            chatProtected = isJust ownVaults,
            chatLocked = isJust ownVaults && isNothing sessionKey
          }

-- | For the apps to call when they go to the background, the screen turns off, or on a panic gesture.
lockAllDuressChats :: User -> CM ()
lockAllDuressChats user = do
  ctIds <- withStore' $ \db -> getUnlockedDuressContactIds db user
  cxt <- chatStoreCxt
  forM_ ctIds $ \ctId ->
    (withStore (\db -> getContact db cxt user ctId) >>= lockDuressChat user) `catchAllErrors` eToView

duressE :: Either D.DuressError a -> CM a
duressE = either (throwCmdError . show) pure
