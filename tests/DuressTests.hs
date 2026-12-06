{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}

module DuressTests where

import qualified Data.ByteString as B
import Data.Either (isLeft)
import Data.Text (Text)
import Data.Char (isAlpha)
import Data.List (nub, sort)
import qualified Data.Text as T
import Data.Time.Clock (NominalDiffTime, UTCTime, addUTCTime, diffUTCTime, getCurrentTime)
import Simplex.Chat.Duress
import Simplex.Chat.Duress.Decoy
import Simplex.Chat.Protocol (maxEncodedMsgLength)
import Test.Hspec

duressTests :: Spec
duressTests = do
  describe "code word setup" $ do
    it "takes one word of 4 or more letters each, all different" $ do
      newPhraseRecord ["pot"] "whale" `shouldReturnLeft` DEPhraseTooShort
      newPhraseRecord ["silver canoe"] "whale" `shouldReturnLeft` DEPhraseTooLong
      newPhraseRecord ["Whale!"] "whale" `shouldReturnLeft` DEPhrasesNotDistinct
      newPhraseRecord [] "whale" `shouldReturnLeft` DENoClearPhrases
      newPhraseRecord (replicate 6 "teapot") "whale" `shouldReturnLeft` DETooManyClearPhrases
  describe "code word check" $ do
    it "finds a clear word as the first word, alone or in a sentence, and it can be used again" $ do
      record <- phrases
      Right (PCClear, record') <- pure $ checkPhrase record "Kettle! Fancy it tonight?"
      length (clearPhrases record') `shouldBe` 2
      fst <$> checkPhrase record' "kettle" `shouldBe` Right PCClear
      fst <$> checkPhrase record' "CANOE, later?" `shouldBe` Right PCClear
    it "does not count the word later in the message" $ do
      record <- phrases
      fst <$> checkPhrase record "fancy the kettle tonight" `shouldBe` Right PCNotFound
      fst <$> checkPhrase record "running late, whale" `shouldBe` Right PCNotFound
    it "matches a word whatever the keyboard's Unicode form" $ do
      Right record <- newPhraseRecord ["caf\233s"] "whale"
      fst <$> checkPhrase record "cafe\769s?" `shouldBe` Right PCClear
    it "finds the duress word" $ do
      record <- phrases
      fst <$> checkPhrase record "whale, how are you" `shouldBe` Right PCDuress
    it "reports no word for ordinary text" $ do
      record <- phrases
      fst <$> checkPhrase record "hello there" `shouldBe` Right PCNotFound
  describe "session unlock" $ do
    it "returns the real key for a clear word" $ do
      (kp, record, keys, wrapped) <- lockedChat
      Right UnlockAnswer {returnedKey, phraseCheck, duressAlert} <- pure $ answerUnlock kp record wrapped "canoe at 6?"
      returnedKey `shouldBe` realKey keys
      phraseCheck `shouldBe` PCClear
      duressAlert `shouldBe` False
    it "returns the decoy key and alerts the peer for the duress word, a wrong word or none" $ do
      (kp, record, keys, wrapped) <- lockedChat
      let decoyFor :: Text -> IO ()
          decoyFor msg = do
            Right UnlockAnswer {returnedKey, duressAlert} <- pure $ answerUnlock kp record wrapped msg
            returnedKey `shouldBe` decoyKey keys
            duressAlert `shouldBe` True
      decoyFor "whale, how are you"
      decoyFor "canoes"
      decoyFor ""
    it "gives the peer's chosen key when the owner decides" $ do
      (kp, _, keys, wrapped) <- lockedChat
      chooseKey kp wrapped True `shouldBe` Right (realKey keys)
      chooseKey kp wrapped False `shouldBe` Right (decoyKey keys)
    it "gives the words of a clear word, masked in the stored message" $ do
      (kp, record, _, wrapped) <- lockedChat
      Right UnlockAnswer {clearWords} <- pure $ answerUnlock kp record wrapped "Canoe at 6?"
      clearWords `shouldBe` Just ["canoe"]
      maskPhraseWords ["canoe"] "Canoe at 6?" `shouldBe` "\8226\8226\8226 at 6?"
      maskPhraseWords ["canoe"] "at 6" `shouldBe` "at 6"
      Right UnlockAnswer {clearWords = duressWords} <- pure $ answerUnlock kp record wrapped "whale"
      duressWords `shouldBe` Nothing
    it "refuses a contact key that gives a known shared secret" $ do
      keys <- newVaultKeys
      r <- wrapVaultKeys (B.replicate 32 0) keys
      r `shouldBe` Left DEBadPublicKey
    it "does not unlock with another peer's key" $ do
      (_, record, _, wrapped) <- lockedChat
      other <- newDuressKeyPair
      isLeft (answerUnlock other record wrapped "canoe") `shouldBe` True
    it "seals new made-up lines to one size under the key it sends" $ do
      keys <- newVaultKeys
      Right empty <- sealAdditions (realKey keys) ""
      Right some <- sealAdditions (decoyKey keys) "made-up lines"
      B.length empty `shouldBe` B.length some
      openAdditions (realKey keys) empty `shouldBe` Just ""
      openAdditions (decoyKey keys) some `shouldBe` Just "made-up lines"
      openAdditions (realKey keys) some `shouldBe` Nothing
    it "fit the duress key message with room to spare" $ do
      keys <- newVaultKeys
      Right sealed <- sealAdditions (decoyKey keys) (B.replicate maxAdditionsContent 1)
      let base64Length n = 4 * ((n + 2) `div` 3)
      base64Length (B.length sealed) + 2000 < maxEncodedMsgLength `shouldBe` True
  describe "decoy history" $ do
    it "is the same for a seed, and different for another seed" $ do
      now <- getCurrentTime
      let since = addUTCTime (-14 * 86400) now
          gen seed = map decoyText $ generateDecoy (B.replicate decoySeedLen seed) [] since now 40
      gen 1 `shouldBe` gen 1
      length (gen 1) >= 40 `shouldBe` True
      length (filter (`elem` gen 2) (gen 1)) * 3 < length (gen 1) `shouldBe` True
    it "falls between the start and now, in order, without repeated lines, on the chat's days" $ do
      now <- getCurrentTime
      let since = addUTCTime (-30 * 86400) now
          realTimes = [addUTCTime (-86400 * fromIntegral d) now | d <- [2, 5, 9 :: Int]]
          ls = generateDecoy (B.replicate decoySeedLen 3) realTimes since now 60
          ts = map decoyTs ls
          key = T.filter isAlpha . T.toLower . decoyText
      all (\t -> t >= since && t < now) ts `shouldBe` True
      ts `shouldBe` sort ts
      length (nub $ map key ls) `shouldBe` length ls
      all (\t -> any (\r -> abs (realToFrac (t `diffTime` r) :: Double) < 24 * 3600) realTimes) ts `shouldBe` True
      any decoySent ls && not (all decoySent ls) `shouldBe` True
    it "is mirrored for the contact" $ do
      now <- getCurrentTime
      let ls = generateDecoy (B.replicate decoySeedLen 5) [] (addUTCTime (-7 * 86400) now) now 20
      map decoySent (mirrorDecoy ls) `shouldBe` map (not . decoySent) ls
      map decoyText (mirrorDecoy ls) `shouldBe` map decoyText ls
    it "is shared sealed under the decoy key, which only the duress answer returns" $ do
      (kp, record, keys, wrapped) <- lockedChat
      Right copy <- sealDecoyCopy (decoyKey keys) "decoy lines"
      openDecoyCopy (realKey keys) copy `shouldBe` Nothing
      Right UnlockAnswer {returnedKey} <- pure $ answerUnlock kp record wrapped "whale"
      openDecoyCopy returnedKey copy `shouldBe` Just "decoy lines"
      Right UnlockAnswer {returnedKey = clearKey} <- pure $ answerUnlock kp record wrapped "canoe"
      openDecoyCopy clearKey copy `shouldBe` Nothing
    it "is empty for a seed of the wrong length" $ do
      now <- getCurrentTime
      generateDecoy "short" [] now now 10 `shouldBe` []
  describe "vaults" $ do
    it "seals both vaults to the same size, and each key opens only its own vault" $ do
      keys <- newVaultKeys
      Right vaults@SealedVaults {vaultA, vaultB} <- sealVaults keys "real history, quite a bit longer than the decoy" "decoy"
      B.length vaultA `shouldBe` B.length vaultB
      openVault (realKey keys) vaults `shouldBe` Just "real history, quite a bit longer than the decoy"
      openVault (decoyKey keys) vaults `shouldBe` Just "decoy"
      other <- newVaultKeys
      openVault (realKey other) vaults `shouldBe` Nothing
    it "re-seals only the vault the session key opens, and both vaults keep one fixed size" $ do
      keys <- newVaultKeys
      Right vaults <- sealVaults keys "real" "decoy"
      Right vaults'@SealedVaults {vaultA, vaultB} <- resealVault (realKey keys) (B.replicate 10000 65) vaults
      B.length vaultA `shouldBe` B.length vaultB
      B.length vaultA `shouldBe` B.length (vaultA' vaults)
      openVault (realKey keys) vaults' `shouldBe` Just (B.replicate 10000 65)
      openVault (decoyKey keys) vaults' `shouldBe` Just "decoy"
      Right vaults'' <- resealVault (decoyKey keys) "decoy, later" vaults'
      openVault (decoyKey keys) vaults'' `shouldBe` Just "decoy, later"
      openVault (realKey keys) vaults'' `shouldBe` Just (B.replicate 10000 65)
      other <- newVaultKeys
      Left e <- resealVault (realKey other) "x" vaults''
      e `shouldBe` DEVaultKeyMismatch
    it "refuses content larger than a vault" $ do
      keys <- newVaultKeys
      r <- sealVaults keys (B.replicate (maxVaultContent + 1) 65) "decoy"
      r `shouldBe` Left DEVaultFull
      Right vaults <- sealVaults keys (B.replicate maxVaultContent 65) "decoy"
      openVault (realKey keys) vaults `shouldBe` Just (B.replicate maxVaultContent 65)
    it "opens the vault matching the key the peer returned" $ do
      (kp, record, keys, wrapped) <- lockedChat
      Right vaults <- sealVaults keys "real" "decoy"
      Right UnlockAnswer {returnedKey} <- pure $ answerUnlock kp record wrapped "whale"
      Just k <- pure $ vaultKeyFromBytes $ vaultKeyBytes returnedKey
      openVault k vaults `shouldBe` Just "decoy"
  where
    phrases = do
      Right record <- newPhraseRecord ["kettle", "canoe"] "whale"
      pure record
    lockedChat = do
      kp <- newDuressKeyPair
      record <- phrases
      keys <- newVaultKeys
      Right wrapped <- wrapVaultKeys (duressPublicKey kp) keys
      pure (kp, record, keys, wrapped)

diffTime :: UTCTime -> UTCTime -> NominalDiffTime
diffTime = diffUTCTime

vaultA' :: SealedVaults -> B.ByteString
vaultA' SealedVaults {vaultA} = vaultA

shouldReturnLeft :: (Show a, Show e, Eq e) => IO (Either e a) -> e -> Expectation
shouldReturnLeft action e = action >>= \case
  Left e' -> e' `shouldBe` e
  Right r -> expectationFailure $ "expected Left, got " <> show r
