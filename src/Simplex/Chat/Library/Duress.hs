{-# OPTIONS_GHC -fno-warn-ambiguous-fields #-}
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
    answerDuressDecision,
    receiveDuressKey,
    lockDuressChat,
    receiveDuressDecoy,
    getDuressDecoy,
    getDuressInfo,
    lockAllDuressChats,
  )
where

import qualified Control.Exception as E
import Control.Logger.Simple (logError)
import Control.Monad (forM_, unless, void, when)
import Control.Monad.Except (runExceptT)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Reader (asks)
import Crypto.Random (getRandomBytes)
import qualified Data.Aeson as J
import Data.ByteString (ByteString)
import qualified Data.ByteString.Base64.URL as B64
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as LB
import Data.Int (Int64)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Functor (($>))
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)
import qualified Simplex.Chat.Duress as D
import Simplex.Chat.Duress.Decoy (DecoyLine, decoySeedLen, generateDecoy, mirrorDecoy)
import Simplex.Chat.Controller
import Simplex.Chat.Library.Internal (chatStoreCxt, sendDirectContactMessage)
import Simplex.Chat.Messages (RcvMessage (..))
import Simplex.Chat.Protocol
import Simplex.Chat.Store.Direct (getContact)
import Simplex.Chat.Store.Duress
import Simplex.Chat.Store.Profiles (getUser)
import Simplex.Chat.Types
import Simplex.Messaging.Compression (compress1, limitDecompress1)
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Crypto.File (CryptoFile (..), CryptoFileArgs (..))
import qualified Simplex.Messaging.Crypto.File as CF
import Simplex.Messaging.Encoding (smpDecode, smpEncode)
import Simplex.Messaging.Util (catchAllErrors, safeDecodeUtf8, tshow)
import System.Directory (removeFile)
import System.FilePath ((</>))
import UnliftIO.STM (atomically)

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
receiveDuressSetup user ct setup
  | not (validDuressSetup setup) = logError "x.duress.setup: invalid"
  | otherwise = receiveValidDuressSetup user ct setup

-- | As the apps make it: 1 to maxClearPhrases clear code words, one word each, 32-byte hashes, a 16-byte salt,
-- and a 32-byte key, so that checking a message costs one hash.
validDuressSetup :: DuressSetup -> Bool
validDuressSetup DuressSetup {publicKey = B64UrlByteString pub, salt = B64UrlByteString s, clearPhrases, duressPhrase} =
  B.length pub == 32 && B.length s == 16 && not (null clearPhrases) && length clearPhrases <= D.maxClearPhrases && all validHash (duressPhrase : clearPhrases)
  where
    validHash DuressPhraseHash {wordCount, phraseHash = B64UrlByteString h} = wordCount == 1 && B.length h == 32

receiveValidDuressSetup :: User -> Contact -> DuressSetup -> CM ()
receiveValidDuressSetup user ct setup = do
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
  -- the contact's key changes only after they destroyed the previous one, which no vault key can be
  -- returned from: the open session is locked, so it is not kept as the real history, and the vaults
  -- are made again with an empty real history
  let keyChanged = maybe False (\d -> peerPublicKey d /= Just peerPub && isJust (ownVaults d)) d_
  when keyChanged $ lockDuressChat user ct
  withStore' $ \db -> setPeerDuressSetup db user ct peerPub setup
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
    Just ContactDuress {ownVaults = Just OwnVaults {wrappedKeys = D.WrappedVaultKeys w}, sessionKey = Nothing, unlockSent, unlockSentAt} -> do
      now <- liftIO getCurrentTime
      -- an unlock whose answer did not come in time is sent again
      when (not unlockSent || maybe True (\t -> diffUTCTime now t > unlockKeyTimeout) unlockSentAt) $ do
        void $ sendDirectContactMessage user ct $ XDuressUnlock $ B64UrlByteString w
        withStore' $ \db -> setUnlockSent db user ct
    _ -> pure ()

receiveDuressUnlock :: User -> Contact -> B64UrlByteString -> CM ()
receiveDuressUnlock user ct (B64UrlByteString w) =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownKeys = Just _, peerSetup = Just _} -> withStore' $ \db -> setPeerPendingUnlock db user ct $ D.WrappedVaultKeys w
    _ -> logError "x.duress.unlock without duress setup"

-- | Runs on each content message while the contact's unlock waits for an answer. Only the first word is
-- checked: a clear code word answers with the real key, the duress word with the decoy key and an
-- alert. With neither, this user is asked once (CEvtContactDuressNoWord) to answer it, and a later
-- message with a code word answers it too. Returns the message to store, with a clear word masked.
answerDuressUnlock :: User -> Contact -> RcvMessage -> MsgContainer -> CM MsgContainer
answerDuressUnlock user ct RcvMessage {msgId} mc@MsgContainer {content} =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just d@ContactDuress {ownKeys = Just kp, peerSetup = Just setup, peerPendingUnlock = Just wrapped, peerDecisionPending} ->
      case D.answerUnlock kp (duressPhraseRecord setup) wrapped (msgContentText content) of
        Left e -> do
          logError $ "duress unlock: " <> tshow e
          pure mc
        Right D.UnlockAnswer {phraseCheck, clearWords} -> case phraseCheck of
          D.PCClear -> do
            answerContactUnlock user ct (Just msgId) d True
            pure $ maybe mc (\ws -> (mc :: MsgContainer) {content = maskContent ws content}) clearWords
          D.PCDuress -> answerContactUnlock user ct (Just msgId) d False $> mc
          D.PCNotFound -> do
            unless peerDecisionPending $ do
              withStore' $ \db -> setPeerDecisionPending db user ct True
              toView $ CEvtContactDuressNoWord user ct
            pure mc
    _ -> pure mc
  where
    maskContent ws = \case
      MCText t -> MCText (D.maskPhraseWords ws t)
      MCLink t p -> MCLink (D.maskPhraseWords ws t) p
      MCImage t i -> MCImage (D.maskPhraseWords ws t) i
      MCVideo t i d -> MCVideo (D.maskPhraseWords ws t) i d
      MCVoice t d -> MCVoice (D.maskPhraseWords ws t) d
      MCFile t -> MCFile (D.maskPhraseWords ws t)
      MCReport t r -> MCReport (D.maskPhraseWords ws t) r
      MCChat t l sig -> MCChat (D.maskPhraseWords ws t) l sig
      MCUnknown tag t j -> MCUnknown tag (D.maskPhraseWords ws t) j

-- | This user's answer to the contact's unlock without a code word: their real history, or the made-up one.
answerDuressDecision :: User -> Contact -> Bool -> CM ()
answerDuressDecision user ct real =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just d@ContactDuress {peerPendingUnlock = Just _} -> answerContactUnlock user ct Nothing d real
    _ -> throwCmdError "no unlock to answer"

-- | Sends the chosen key with new made-up lines sealed under it: none for the real key, so both answers
-- look the same. The made-up history also replaces this user's own chat until the contact unlocks with
-- a code word.
answerContactUnlock :: User -> Contact -> Maybe Int64 -> ContactDuress -> Bool -> CM ()
answerContactUnlock user ct keepMsgId d real = case d of
  ContactDuress {ownKeys = Just kp, peerSetup = Just setup, peerPendingUnlock = Just wrapped, peerDecoy, peerDecoyEnd, mirrorActive} -> do
    vKey <- either (throwCmdError . show) pure $ D.chooseKey kp wrapped real
    ls <- if real then pure [] else newDecoyLines user ct peerDecoyEnd
    additions <- liftIO (D.sealAdditions vKey $ decoyAdditions ls) >>= duressE
    void $ sendDirectContactMessage user ct $ XDuressKey (B64UrlByteString $ D.vaultKeyBytes vKey) (Just $ B64UrlByteString additions)
    withStore' $ \db -> setPeerUnlockAnswered db user ct setup (not real)
    if real
      then do
        withStore' (\db -> hideMirror db user ct keepMsgId) >>= duressE
        when mirrorActive $ toView $ CEvtContactDuressRestored user ct
      else do
        now <- liftIO getCurrentTime
        withStore' $ \db -> setPeerDecoyEnd db user ct now
        -- the first time, the made-up history starts with the copy sent at setup
        let copy = if mirrorActive then [] else maybe [] (openPeerDecoy vKey) peerDecoy
            shown = mirrorDecoy (copy <> ls)
        items <- liftIO $ decoyItems shown
        withStore' (\db -> showMirror db user ct keepMsgId items) >>= duressE
        withStore' $ \db -> setPeerDecoyOpen db user ct shown
        toView $ CEvtContactDuressAlert user ct shown
  _ -> pure ()

-- | Made-up lines for the time since the last ones, as many as the messages of the chat in that time,
-- at its times of day, so the made-up history grows as the chat does.
newDecoyLines :: User -> Contact -> Maybe UTCTime -> CM [DecoyLine]
newDecoyLines user ct@Contact {createdAt} end_ = do
  now <- liftIO getCurrentTime
  let since = fromMaybe createdAt end_
  times <- filter (> since) <$> withStore' (\db -> getMsgItemTimes db user ct)
  seed <- liftIO $ getRandomBytes decoySeedLen
  pure $ if null times then [] else generateDecoy seed times since now (min 300 $ length times)

-- | The compressed lines, the oldest dropped until they fit.
decoyAdditions :: [DecoyLine] -> ByteString
decoyAdditions ls
  | B.length a <= D.maxAdditionsContent || null ls = a
  | otherwise = decoyAdditions $ drop (max 1 $ length ls `div` 4) ls
  where
    a = smpEncode $ compress1 $ LB.toStrict $ J.encode ls

-- | A key that arrives later than unlockKeyTimeout after the unlock opens nothing; the next message sends
-- the unlock again. The apps also lock at once an unlock that comes while the chat is not in front.
receiveDuressKey :: User -> Contact -> B64UrlByteString -> Maybe B64UrlByteString -> CM ()
receiveDuressKey user ct (B64UrlByteString k) additions_ =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownVaults = Just OwnVaults {sealedVaults}, sessionKey = Nothing, unlockSent = True, unlockSentAt} -> do
      now <- liftIO getCurrentTime
      if maybe True (\t -> diffUTCTime now t > unlockKeyTimeout) unlockSentAt
        then withStore' $ \db -> clearUnlockSent db user ct
        else case D.vaultKeyFromBytes k of
          Just vKey | Just history <- D.openVault vKey sealedVaults -> do
            restoreFile <- restoreVaultFile
            extra <- liftIO $ decoyItems $ maybe [] (\(B64UrlByteString a) -> openDecoyLines vKey a) additions_
            withStore' (\db -> unlockOwnHistory db user ct vKey sealedVaults history restoreFile extra) >>= \case
              True -> toView $ CEvtDuressChatUnlocked user ct
              False -> logError "x.duress.key: the vault does not decode, the chat stays locked"
          _ -> logError "x.duress.key opens no vault"
    _ -> logError "x.duress.key without a pending unlock"

unlockKeyTimeout :: NominalDiffTime
unlockKeyTimeout = 3600

-- | Moves the chat's items into the vault this session opened and drops the session key.
-- Small complete files go into the vault with their items; every file of the chat is deleted from
-- the files folder once the lock is stored, so no file of a locked chat stays on the device.
lockDuressChat :: User -> Contact -> CM ()
lockDuressChat user ct =
  withStore' (\db -> getContactDuress db user ct) >>= \case
    Just ContactDuress {ownVaults = Just OwnVaults {sealedVaults}, sessionKey = Just vKey, mirrorActive = True, mirrorKey = Just mKey, realLocal} -> do
      -- the chat shows the contact's made-up history: this user's own items are in real_local
      let real = fromMaybe [] $ openItems mKey =<< realLocal
      folder_ <- chatReadVar filesFolder
      contents <- maybe (pure M.empty) (\folder -> liftIO $ readVaultFiles folder real) folder_
      withStore' (\db -> lockOwnHistoryMirrored db user ct vKey sealedVaults (vaultFile contents) mKey real) >>= duressE
      forM_ folder_ $ \folder -> liftIO $ deleteItemFiles folder real
      toView $ CEvtDuressChatLocked user ct
    Just ContactDuress {ownVaults = Just OwnVaults {sealedVaults}, sessionKey = Just vKey} -> do
      folder_ <- chatReadVar filesFolder
      contents <- maybe (pure M.empty) (\folder -> withStore' (\db -> getVaultItems db user ct) >>= liftIO . readVaultFiles folder) folder_
      withStore' (\db -> lockOwnHistory db user ct vKey sealedVaults (vaultFile contents)) >>= duressE >>= \items ->
        forM_ folder_ $ \folder -> liftIO $ deleteItemFiles folder items
      toView $ CEvtDuressChatLocked user ct
    _ -> pure ()
  where
    deleteItemFiles folder items = forM_ items $ \case
      VaultItem {file = Just VaultFile {filePath = Just path}} -> void $ E.try @E.SomeException $ removeFile $ folder </> T.unpack path
      _ -> pure ()
    vaultFile contents VaultFile {fileName, filePath = path_, fileSize, chunkSize, fileStatus, fileProtocol, fileType, fileInline} = do
      content <- (`M.lookup` contents) =<< path_
      Just VaultFile {fileName, filePath = Nothing, fileSize, chunkSize, fileStatus, cryptoKey = Nothing, cryptoNonce = Nothing, fileProtocol, fileType, fileInline, fileData = Just $ B64UrlByteString content}

-- | Contents of the complete files small enough to keep in a vault (as images and voice messages
-- the apps send), newest first, until a vault would be full.
readVaultFiles :: FilePath -> [VaultItem] -> IO (M.Map Text ByteString)
readVaultFiles folder = go 0 M.empty . reverse
  where
    go :: Int -> M.Map Text ByteString -> [VaultItem] -> IO (M.Map Text ByteString)
    go _ m [] = pure m
    go total m (VaultItem {file = Just VaultFile {filePath = Just path, fileSize, fileStatus, cryptoKey, cryptoNonce}} : is)
      | fileStatus `elem` [Just "snd_complete", Just "rcv_complete"] && fileSize <= maxVaultFileSize && total + fromIntegral fileSize <= D.maxVaultContent = do
          let args = CFArgs <$> (either (const Nothing) Just . C.sbKey . unB64 =<< cryptoKey) <*> (either (const Nothing) Just . C.cbNonce . unB64 =<< cryptoNonce)
          r <- runExceptT $ CF.readFile $ CryptoFile (folder </> T.unpack path) (if isJust cryptoKey then args else Nothing)
          case r of
            Right content -> go (total + fromIntegral fileSize) (M.insert path (LB.toStrict content) m) is
            Left _ -> go total m is
    go total m (_ : is) = go total m is
    unB64 (B64UrlByteString b) = b

maxVaultFileSize :: Int64
maxVaultFileSize = 261120

-- | A kept file is written back encrypted with a new key, under a new random name.
restoreVaultFile :: CM (VaultFile -> IO (Maybe VaultFile))
restoreVaultFile = do
  folder_ <- chatReadVar filesFolder
  g <- asks random
  pure $ \VaultFile {fileName, fileSize, chunkSize, fileStatus, fileProtocol, fileType, fileInline, fileData} -> case (folder_, fileData) of
    (Just folder, Just (B64UrlByteString content)) -> do
      name <- safeDecodeUtf8 . B64.encodeUnpadded <$> getRandomBytes 18
      cfArgs@CFArgs {fileKey, fileNonce} <- atomically $ CF.randomArgs g
      r <- runExceptT $ CF.writeFile (CryptoFile (folder </> T.unpack name) (Just cfArgs)) (LB.fromStrict content)
      pure $ case r of
        Right () ->
          Just VaultFile {fileName, filePath = Just name, fileSize, chunkSize, fileStatus, cryptoKey = Just $ B64UrlByteString $ C.unSbKey fileKey, cryptoNonce = Just $ B64UrlByteString $ C.unCbNonce fileNonce, fileProtocol, fileType, fileInline, fileData = Nothing}
        Left _ -> Nothing
    _ -> pure Nothing

-- | Lines sent with a key: none for the real key.
openDecoyLines :: D.VaultKey -> ByteString -> [DecoyLine]
openDecoyLines vKey blob = fromMaybe [] $ do
  compressed <- D.openAdditions vKey blob
  json <- either (const Nothing) Just $ limitDecompress1 (1024 * 1024) =<< smpDecode compressed
  J.decodeStrict json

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
      Nothing -> DuressInfo False False False False False False False
      Just ContactDuress {ownKeys, peerSetup, peerSetupPending, peerAlert, ownVaults, sessionKey, peerDecisionPending} ->
        DuressInfo
          { ownPhrasesSet = isJust ownKeys,
            contactPhrasesSet = isJust peerSetup,
            contactPhrasesChanged = isJust peerSetupPending,
            contactAlert = peerAlert,
            chatProtected = isJust ownVaults,
            chatLocked = isJust ownVaults && isNothing sessionKey,
            contactUnlockPending = peerDecisionPending
          }

-- | For the apps to call when they go to the background, the screen turns off, or on a panic gesture.
-- | Locks the unlocked chats of every user, hidden ones too: on hiding the app, after inactivity,
-- on the panic gesture, and when the chat starts, after a crash or a forced stop.
lockAllDuressChats :: CM ()
lockAllDuressChats = do
  chats <- withStore' getUnlockedDuressChats
  cxt <- chatStoreCxt
  forM_ chats $ \(userId, ctId) ->
    ( do
        user <- withStore (`getUser` userId)
        withStore (\db -> getContact db cxt user ctId) >>= lockDuressChat user
    )
      `catchAllErrors` eToView

duressE :: Either D.DuressError a -> CM a
duressE = either (throwCmdError . show) pure
