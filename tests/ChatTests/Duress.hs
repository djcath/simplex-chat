{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}

module ChatTests.Duress where

import ChatClient
import ChatTests.DBUtils
import ChatTests.Utils
import Control.Concurrent.STM (newTVarIO)
import Control.Monad.Except (runExceptT)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy.Char8 as LB
import Data.Time.Clock (addUTCTime, getCurrentTime)
import Simplex.Chat.Controller (ChatConfig (..), ChatHooks (..), defaultChatHooks)
import Simplex.Chat.Options (ChatOpts (..))
import qualified Simplex.Messaging.Agent.Store.DB as DB
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Crypto.File (CryptoFile (..), CryptoFileArgs (..))
import qualified Simplex.Messaging.Crypto.File as CF
import System.Directory (copyFile, listDirectory)
import System.FilePath ((</>))
import Test.Hspec hiding (it)
#if defined(dbPostgres)
import Database.PostgreSQL.Simple (Only (..))
#else
import Database.SQLite.Simple (Only (..))
#endif

chatDuressTests :: SpecWith TestParams
chatDuressTests = do
  it "clear phrase unlocks without alert, duress and wrong phrases alert the contact" testDuressUnlock
  it "clear phrases can be used again" testDuressClearPhraseReused
  it "contact can force a relock" testDuressRequestCheck
  it "phrases need a verified contact" testDuressNeedsVerification
  it "changed phrases apply only after the contact accepts them" testDuressChangedPhrases
  it "history leaves the database on lock and only the clear phrase brings it back" testDuressHistory
  it "contact sees the decoy the user's screen shows, only after a duress unlock" testDuressContactSeesDecoy
  it "apps read the duress state, the contacts under duress, and lock all chats at once" testDuressAppState
  it "duress app fixtures" testDuressAppFixtures
  it "small files are kept only inside the vault while the chat is locked" testDuressSealsFiles

testDuressUnlock :: HasCallStack => TestParams -> IO ()
testDuressUnlock =
  testChat2 aliceProfile bobProfile $ \alice bob -> do
    setupDuress alice bob
    lockChat alice
    alice #> "@bob hey, silver canoe at 6?"
    bob <# "alice> hey, \8226\8226\8226 \8226\8226\8226 at 6?"
    alice <## "bob: chat unlocked"
    lockChat alice
    alice #> "@bob blue whale bay, how are you"
    bob <## "alice: duress"
    bob <# "alice> blue whale bay, how are you"
    alice <## "bob: chat unlocked"
    lockChat alice
    alice #> "@bob hello"
    bob <## "alice: duress"
    bob <# "alice> hello"
    alice <## "bob: chat unlocked"
    bob ##> "/_duress clear @2"
    bob <## "ok"

testDuressClearPhraseReused :: HasCallStack => TestParams -> IO ()
testDuressClearPhraseReused =
  testChat2 aliceProfile bobProfile $ \alice bob -> do
    setupDuress alice bob
    lockChat alice
    alice #> "@bob orange kettle later?"
    bob <# "alice> \8226\8226\8226 \8226\8226\8226 later?"
    alice <## "bob: chat unlocked"
    lockChat alice
    alice #> "@bob orange kettle later?"
    bob <# "alice> \8226\8226\8226 \8226\8226\8226 later?"
    alice <## "bob: chat unlocked"
    -- no alert for the second use
    bob ##> "/_duress info @2"
    bob <## "alice: duress"
    bob <## "own phrases: yes, contact phrases: yes, changed: no"
    bob <## "alert: no, protected: yes, locked: no"

testDuressRequestCheck :: HasCallStack => TestParams -> IO ()
testDuressRequestCheck =
  testChat2 aliceProfile bobProfile $ \alice bob -> do
    setupDuress alice bob
    bob ##> "/_duress check @2"
    bob <## "ok"
    alice <## "bob: chat locked"
    alice #> "@bob silver canoe, all fine"
    bob <# "alice> \8226\8226\8226 \8226\8226\8226, all fine"
    alice <## "bob: chat unlocked"

testDuressNeedsVerification :: HasCallStack => TestParams -> IO ()
testDuressNeedsVerification =
  testChat2 aliceProfile bobProfile $ \alice bob -> do
    connectUsers alice bob
    alice ##> setPhrasesCmd
    alice <## "bad chat command: verify the contact's security code before setting duress phrases"

testDuressChangedPhrases :: HasCallStack => TestParams -> IO ()
testDuressChangedPhrases =
  testChat2 aliceProfile bobProfile $ \alice bob -> do
    setupDuress alice bob
    alice ##> "/_duress set @2 {\"clearWords\":[\"purple lamp post\"],\"duressWords\":\"grey stone wall\"}"
    alice <## "ok"
    bob <## "alice: new duress phrases, accept them in person"
    lockChat alice
    alice #> "@bob purple lamp post"
    bob <## "alice: duress"
    bob <# "alice> purple lamp post"
    alice <## "bob: chat unlocked"
    bob ##> "/_duress accept @2"
    bob <## "ok"
    lockChat alice
    alice #> "@bob purple lamp post again"
    bob <# "alice> \8226\8226\8226 \8226\8226\8226 \8226\8226\8226 again"
    alice <## "bob: chat unlocked"
    bob ##> "/_duress accept @2"
    bob <## "bad chat command: no new duress phrases to accept"

testDuressHistory :: HasCallStack => TestParams -> IO ()
testDuressHistory =
  testChat2 aliceProfile bobProfile $ \alice bob -> do
    setupDuress alice bob
    alice #> "@bob the real plan"
    bob <# "alice> the real plan"
    bob #> "@alice noted"
    alice <# "bob> noted"
    realHistory <- getChat alice
    lockChat alice
    getChat alice `shouldReturn` [(1, "chat banner")]
    -- duress: the decoy vault opens, with none of the real messages; the contact is minutes old,
    -- so its generated small talk, which stays within the chat's lifetime, is short or empty
    alice #> "@bob blue whale bay"
    bob <## "alice: duress"
    bob <# "alice> blue whale bay"
    alice <## "bob: chat unlocked"
    decoy <- getChat alice
    take 1 decoy `shouldBe` [(1, "chat banner")]
    last decoy `shouldBe` (1, "blue whale bay")
    any (`elem` decoy) [(1, "the real plan"), (0, "noted")] `shouldBe` False
    -- decoy items have shared message IDs and read flags as real items do
    withCCTransaction alice (\db -> DB.query_ db "SELECT DISTINCT length(shared_msg_id) FROM chat_items WHERE shared_msg_id IS NOT NULL") `shouldReturn` [Only (16 :: Int)]
    withCCTransaction alice (\db -> DB.query_ db "SELECT count(1) FROM chat_items WHERE item_viewed = 0 AND item_sent = 0 AND item_status = 'rcv_read'") `shouldReturn` [Only (0 :: Int)]
    alice #> "@bob just small talk"
    bob <# "alice> just small talk"
    lockChat alice
    getChat alice `shouldReturn` [(1, "chat banner")]
    -- clear: the real vault opens; the duress session stays in the decoy vault
    alice #> "@bob silver canoe"
    bob <# "alice> \8226\8226\8226 \8226\8226\8226"
    alice <## "bob: chat unlocked"
    getChat alice `shouldReturn` (realHistory <> [(1, "silver canoe")])
    lockChat alice
    alice #> "@bob red herring"
    bob <## "alice: duress"
    bob <# "alice> red herring"
    alice <## "bob: chat unlocked"
    getChat alice `shouldReturn` (decoy <> [(1, "just small talk"), (1, "red herring")])
  where
    getChat :: HasCallStack => TestCC -> IO [(Int, String)]
    getChat cc = do
      cc ##> "/_get chat @2 count=100"
      chat <$> getTermLine cc

testDuressContactSeesDecoy :: HasCallStack => TestParams -> IO ()
testDuressContactSeesDecoy =
  testChat2 aliceProfile bobProfile $ \alice bob -> do
    -- a contact of three weeks, so that the decoy, which stays within the chat's lifetime, has lines
    connectUsers alice bob
    threeWeeksAgo <- addUTCTime (-21 * 86400) <$> getCurrentTime
    withCCTransaction alice $ \db -> DB.execute db "UPDATE contacts SET created_at = ? WHERE contact_id = 2" (Only threeWeeksAgo)
    setupDuress_ alice bob
    getDecoy bob `shouldReturn` []
    lockChat alice
    alice #> "@bob silver canoe"
    bob <# "alice> \8226\8226\8226 \8226\8226\8226"
    alice <## "bob: chat unlocked"
    getDecoy bob `shouldReturn` []
    lockChat alice
    alice #> "@bob blue whale bay"
    bob <## "alice: duress"
    bob <# "alice> blue whale bay"
    alice <## "bob: chat unlocked"
    aliceScreen <- getChat alice
    bobDecoy <- getDecoy bob
    length bobDecoy >= 12 `shouldBe` True
    -- bob's lines are alice's decoy, mirrored: what alice sent, bob received
    map (\(d, t) -> (1 - d, t)) bobDecoy `shouldBe` filter (`notElem` [(1, "chat banner"), (1, "blue whale bay")]) aliceScreen
    bob ##> "/_duress clear @2"
    bob <## "ok"
    getDecoy bob `shouldReturn` []
  where
    getDecoy :: HasCallStack => TestCC -> IO [(Int, String)]
    getDecoy cc = do
      cc ##> "/_duress decoy @2"
      read <$> getTermLine cc
    getChat :: HasCallStack => TestCC -> IO [(Int, String)]
    getChat cc = do
      cc ##> "/_get chat @2 count=100"
      chat <$> getTermLine cc

testDuressAppState :: HasCallStack => TestParams -> IO ()
testDuressAppState =
  testChat2 aliceProfile bobProfile $ \alice bob -> do
    connectUsers alice bob
    alice ##> "/_duress info @2"
    alice <## "bob: duress"
    alice <## "own phrases: no, contact phrases: no, changed: no"
    alice <## "alert: no, protected: no, locked: no"
    setupDuress_ alice bob
    alice ##> "/_duress info @2"
    alice <## "bob: duress"
    alice <## "own phrases: yes, contact phrases: yes, changed: no"
    alice <## "alert: no, protected: yes, locked: no"
    alice ##> "/_duress lock all 1"
    alice <### ["bob: chat locked", "ok"]
    alice ##> "/_duress lock all 1"
    alice <## "ok"
    alice ##> "/_duress info @2"
    alice <## "bob: duress"
    alice <## "own phrases: yes, contact phrases: yes, changed: no"
    alice <## "alert: no, protected: yes, locked: yes"
    bob ##> "/_duress alerts 1"
    bob <## "duress alerts: []"
    alice #> "@bob blue whale bay"
    bob <## "alice: duress"
    bob <# "alice> blue whale bay"
    alice <## "bob: chat unlocked"
    bob ##> "/_duress alerts 1"
    bob <## "duress alerts: [2]"
    bob ##> "/_duress info @2"
    bob <## "alice: duress"
    bob <## "own phrases: yes, contact phrases: yes, changed: no"
    bob <## "alert: yes, protected: yes, locked: no"
    bob ##> "/_duress clear @2"
    bob <## "ok"
    bob ##> "/_duress alerts 1"
    bob <## "duress alerts: []"

-- | Recordings for the Kotlin and iOS tests (tests/fixtures/api/duress): the owner's lock and unlock
-- events and the reloaded chat, the contact's alert and the commands the contact's app calls.
testDuressAppFixtures :: HasCallStack => TestParams -> IO ()
testDuressAppFixtures ps = do
  aliceEvents <- newTVarIO []
  bobEvents <- newTVarIO []
  let cfg events = testCfg {chatHooks = defaultChatHooks {eventHook = Just $ \_ evt -> evt <$ recordDuressEvent events evt}}
  withNewTestChatCfgOpts ps (cfg aliceEvents) testOpts {markRead = False} "alice" aliceProfile $ \alice ->
    withNewTestChatCfgOpts ps (cfg bobEvents) testOpts {markRead = False} "bob" bobProfile $ \bob -> do
      setupDuress alice bob
      eventsFixture "duress/owner-events" aliceEvents $ do
        lockChat alice
        alice #> "@bob silver canoe"
        bob <# "alice> \8226\8226\8226 \8226\8226\8226"
        alice <## "bob: chat unlocked"
      withCCTransaction alice (\db -> DB.query db "SELECT item_status FROM chat_items WHERE item_text = ?" (Only ("silver canoe" :: String))) `shouldEventuallyReturn` [Only ("snd_rcvd ok complete" :: String)]
      -- the apps lock an unlock that comes while the chat is not in front
      apiFixture "duress/owner" alice [] FixtureRequests {frMarkdown = [], frUris = [], frCommands = ["/_get chat @2 count=1", "/_duress info @2", "/_duress lock @2"]}
      alice <## "bob: chat locked"
      eventsFixture "duress/contact-events" bobEvents $ do
        alice #> "@bob blue whale bay"
        bob <## "alice: duress"
        bob <# "alice> blue whale bay"
        alice <## "bob: chat unlocked"
      apiFixture "duress/contact" bob [] FixtureRequests {frMarkdown = [], frUris = [], frCommands = ["/_duress info @2", "/_duress alerts 1", "/_duress decoy @2"]}

testDuressSealsFiles :: HasCallStack => TestParams -> IO ()
testDuressSealsFiles =
  testChat2 aliceProfile bobProfile $ \alice bob -> withXFTPServer alice $ do
    setupDuress alice bob
    let aliceFiles = tmpFile alice "alice_app_files"
    alice #$> ("/_files_folder " <> aliceFiles, id, "ok")
    copyFile "./tests/fixtures/test.jpg" (aliceFiles </> "test.jpg")
    original <- B.readFile "./tests/fixtures/test.jpg"
    alice ##> "/_send @2 json [{\"filePath\": \"test.jpg\", \"msgContent\": {\"text\":\"\",\"type\":\"image\",\"image\":\"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAgAAAAIAQMAAAD+wSzIAAAABlBMVEX///+/v7+jQ3Y5AAAADklEQVQI12P4AIX8EAgALgAD/aNpbtEAAAAASUVORK5CYII=\"}}]"
    alice <# "/f @bob test.jpg"
    alice <## "use /fc 1 to cancel sending"
    bob <# "alice> sends file test.jpg (136.5 KiB / 139737 bytes)"
    bob <## "use /fr 1 [<dir>/ | <path>] to receive it"
    alice <## "completed uploading file 1 (test.jpg) for bob"
    lockChat alice
    -- the file is kept only inside the vault: none of the chat's files stays in the folder
    listDirectory aliceFiles `shouldReturn` []
    -- duress: nothing of the file comes back
    alice #> "@bob blue whale bay"
    bob <## "alice: duress"
    bob <# "alice> blue whale bay"
    alice <## "bob: chat unlocked"
    fileRecords alice `shouldReturn` []
    listDirectory aliceFiles `shouldReturn` []
    lockChat alice
    -- clear: the file is written back, encrypted with a new key under a new name
    alice #> "@bob silver canoe"
    bob <# "alice> \8226\8226\8226 \8226\8226\8226"
    alice <## "bob: chat unlocked"
    [(path, Just key, Just nonce)] <- fileRecords alice
    listDirectory aliceFiles `shouldReturn` [path]
    path `shouldNotBe` "test.jpg"
    Right restored <- runExceptT $ CF.readFile $ CryptoFile (aliceFiles </> path) (Just $ CFArgs (C.unsafeSbKey key) (either error id $ C.cbNonce nonce))
    LB.toStrict restored `shouldBe` original
  where
    fileRecords :: TestCC -> IO [(FilePath, Maybe B.ByteString, Maybe B.ByteString)]
    fileRecords cc = withCCTransaction cc $ \db -> DB.query_ db "SELECT file_path, file_crypto_key, file_crypto_nonce FROM files WHERE file_path IS NOT NULL"

setupDuress :: HasCallStack => TestCC -> TestCC -> IO ()
setupDuress alice bob = connectUsers alice bob >> setupDuress_ alice bob

setupDuress_ :: HasCallStack => TestCC -> TestCC -> IO ()
setupDuress_ alice bob = do
  verifyContact alice "bob" bob "alice"
  alice ##> setPhrasesCmd
  alice <## "ok"
  bob <## "alice: duress phrases received"
  bob ##> "/_duress set @2 {\"clearWords\":[\"green tea pot\"],\"duressWords\":\"red fox runs\"}"
  bob <## "ok"
  alice <## "bob: duress phrases received"
  where
    verifyContact :: HasCallStack => TestCC -> String -> TestCC -> String -> IO ()
    verifyContact cc1 name1 cc2 name2 = do
      cc1 ##> ("/code " <> name1)
      code <- getTermLine cc1
      cc1 ##> ("/verify " <> name1 <> " " <> code)
      cc1 <## "connection verified"
      cc2 ##> ("/verify " <> name2 <> " " <> code)
      cc2 <## "connection verified"

setPhrasesCmd :: String
setPhrasesCmd = "/_duress set @2 {\"clearWords\":[\"orange kettle\",\"silver canoe\"],\"duressWords\":\"blue whale bay\"}"

lockChat :: HasCallStack => TestCC -> IO ()
lockChat alice = do
  alice ##> "/_duress lock @2"
  alice <### ["bob: chat locked", "ok"]
