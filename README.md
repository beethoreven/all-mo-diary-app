# 中文

## 全心日記 — Android App

一天一篇的 Android 日記 App（Flutter）。日記存在手機上，可以選擇備份到使用者自己的 Google 雲端硬碟。這份文件分成兩個獨立的部分，請依需求閱讀:

- **[專案報告](#專案報告)**：App 做什麼、資料放在哪裡、為什麼這樣設計
- **[架設 SOP](#架設-sop)**：在本機建置、測試、打包正式版的步驟

這兩部分刻意分開，不要交叉閱讀；報告是背景知識，SOP 是操作手冊。

---

## 專案報告

### 這是什麼

每天寫一篇日記，可以加圖片與影片、記下當天的心情，用行事曆與搜尋回頭找。沒有帳號也能用；登入 Google 之後才有雲端備份、匯出匯入、意見回饋這些功能。

### 系統架構

```
all-mo-diary/                    ← meta repo，本身不部署
├── all-mo-diary-app/            ← 本 repo，Flutter Android App
├── all-mo-diary-web/            ← 網站與管理後台（GitHub Pages）
└── router-backend/              ← 共用後端（Render），全心日記的 API 在 /all-mo-diary
```

App 只在四件事上用到後端：每天一次的檢查（強制更新門檻、公告、字體清單）、意見回饋、用 Google 登入換 App 自己的通行證，以及匯入舊格式的匯出檔時轉換格式。只有最後這件事會把日記文字送到後端，而且轉完就丟、不保存。

### 日記只在使用者手上

- 日記存在手機的資料庫（drift／SQLite）。
- 雲端備份放在使用者自己的 Google 雲端硬碟：日記放在 App 專用、使用者看不到的區域（`drive.appdata`），圖片與影片放在看得到的「全心日記」資料夾，手機遺失時照片還看得到。雲端的權限只在使用者打開對應的開關時才要求。
- 刪除會留下標記，另一支手機不會把刪掉的日記同步回來；任何手機上的資料，都要等它依賴的雲端步驟確定成功才刪。
- 打開「圖片與影片存到雲端」是為了省手機空間，所以圖片與影片上傳並核對無誤後，手機上就不再長期保存。剛加的或剛看過的先留在暫存區，7 天沒看就刪，讓剛寫好的日記不必馬上重新下載；已經超過 7 天沒看的（例如剛打開開關時的舊圖片），核對無誤就直接刪。刪掉之後要看時再從雲端下載，沒有網路時看不到。「核對無誤」是指雲端當下回報的 MD5 跟手機上的檔案相同：雲端沒有回報，或檔案已經被使用者從自己的雲端硬碟刪掉，手機上的那一份就留著（後者會重新上傳）。
- 要先打開「日記與雲端同步」，才能打開「圖片與影片存到雲端」；後者還開著時，前者不能關。因為雲端上沒有日記用到的圖片與影片，任何一支手機都能清，而只有拿得到全部日記的手機，才知道哪些沒人用。
- 每天第一次同步成功後，以及每次按「現在同步」時，App 會拿雲端上的圖片與影片跟全部日記比對：沒有日記用到、而且上傳滿 7 天的，移到雲端硬碟的垃圾桶；還用到卻在垃圾桶的，還原；還用到但雲端沒有的，由還有檔案的手機重新上傳。只清這支手機曾在同步過的日記裡看過的：其他的可能屬於另一支沒有同步日記的手機（2.2.1 以前可以只開圖片）。有任何一篇日記讀不懂時，當天不比對。
- 還沒上傳就從日記拿掉的圖片或影片，如果那篇日記的文字已經到了雲端，手機上的檔案會多留 7 天：另一支手機可能剛好留下有那張圖的版本，而這是唯一的一份。
- 關掉「圖片與影片存到雲端」時，先告訴使用者大約要下載多少，全部下載回手機才關。空間不足就刪掉這次下載的，開關維持開著；斷線則留著進度，下次接著做。
- 圖片一次上傳幾張、影片一次一支並分成大塊傳，時間不會大多花在等雲端回覆。匯入完成後，圖片與影片的上傳在背景進行，不讓匯入等它。設定裡可以打開「只在 Wi‑Fi 上傳圖片與影片」（預設關）：用行動網路時先留在手機上，接上 Wi‑Fi 再上傳；日記的文字與下載不受影響。

### 匯出檔整份加密

匯出把所有日記、圖片、影片打包成一個檔案放到使用者的雲端硬碟，整份用 AES-256-GCM 加密：每 1 MiB 一段個別加密，換掉、調換或截掉任何一段都解不開。金鑰放在 App 專用的雲端區域，我們拿不到，所以只有同一個 Google 帳號能匯入。檔名不帶個人資訊。

大檔（匯出檔、影片）分段上傳，不限總共多久，只限多久完全沒有進度。連線斷掉或手機換了網路時，先問雲端收到哪裡，再用新的連線從那裡接著傳（`lib/services/resumable_upload.dart`）。Google 套件內建的分段上傳只在伺服器回錯誤時重試，連線斷掉就整個失敗，所以不用它。匯出與匯入期間螢幕不會自動關閉，因為有些手機在關螢幕後會讓 App 停住；匯出頁會顯示目前是第幾步、做到多少。只在雲端的圖片一次下載 6 張，再依序放進匯出檔；影片一次一支。

匯出、匯入、從雲端取回與大量上傳時，App 會開一個前景服務（`WorkService.kt`、`lib/services/work_notice.dart`），切到別的 App 或關螢幕也能做完；沒有它，手機很快就會停掉 App 的網路。Android 要求這種服務顯示通知，所以使用者自己開始的工作會先問通知權限，不允許也照樣做完。從最近使用滑掉 App，或 Android 15 起一天超過 6 小時，工作就會停。

匯入另外接受沒加密的「轉移包」：內容相同的 zip，在電腦上做出來，用來把其他 App 的日記搬進來。App 自己不會匯出這種檔案。

**格式版本**：檔案裡的 `data.json` 記著格式版本，跟 App 的版本號分開算（第 1 版是 App 1.0.0，第 2 版從 1.1.0 起多了影片，第 3 版從 2.0.0 起每篇多了心情）。比這支 App 新的檔案不能匯入，會請使用者先更新；比較舊的檔案，App 只把 `data.json`（不含圖片與影片）送到後端，由後端一版一版轉成最新格式（1→2→3），轉完就丟、不保存，需要登入與網路，每個帳號每天 5 次。每一版的欄位定義、轉換程式與樣本檔都在 router-backend 的 `apps/all_mo_diary/export_formats/`；最新一版的樣本同時是這裡的 `test/fixtures/export_v3.json`，測試確認匯出的內容跟它一致。改格式時兩邊要一起改（做法寫在那個資料夾的 `__init__.py` 開頭）。

一次可以選好幾個檔案，會一個接一個匯入。其中一個不能匯入（損壞、另一個帳號匯出的、不是匯出檔）時只略過那一個，其他照樣匯入，最後列出哪些沒匯入與原因。同一天手機上已有另一篇日記時，每個檔案各問一次。

### 暫存檔都有刪除的時機

App 在手機上留下的每一種暫存檔都由 App 自己刪，最多留 7 天。Android 只在空間不足或 App 很久沒開時才清暫存區，不能靠它。

反過來，正在處理的檔案也不能放在暫存區：手機空間不足時，Android 大約每分鐘清一次所有 App 的暫存區，正在使用的 App、剛寫好的檔案也一樣。所以選好還在排隊的圖片、匯入檔、匯出匯入的工作檔，以及下載到一半的圖片與影片，都放在 App 自己的資料夾（`files/work/`，不在自動備份的範圍）。暫存區只放不見了也能再下載的東西。

- **選進來的檔案**：Android 的選檔與選圖畫面交給 App 的不是原檔，而是放在 App 暫存區的一份副本。選好就先把它搬到 `files/work/`，匯入的檔案與加進日記的照片原圖，讀完就刪。使用者自己的檔案不動。
- **已經在雲端的圖片與影片**（剛上傳的，或下載來看的）：7 天沒看就刪，但每一個都先問過雲端還有沒有。雲端已經沒有的話，手機上這一份就是最後一份，會改回手機的正本並重新上傳。問不到雲端時（沒有網路、沒有登入、登入的是別的帳號）先留著，問得到時再刪。日記刪掉，或圖片從日記拿掉，也會刪；還沒上傳的最多再留 7 天（原因見上面）。
- **匯出與匯入的工作檔**：做完就刪。匯出時從雲端下載的圖片與影片，裝進匯出檔就刪。
- **做到一半 App 被關掉留下的檔案**：下次打開 App 時刪，下載與轉檔的半成品要超過 1 小時沒有動。
- **使用記錄與當機內容**：7 天。

什麼時候檢查，集中在 `lib/services/housekeeping.dart`（日記還在用的圖片與影片除外：要問雲端，所以跟著同步做）。打開 App 時全部檢查；從背景回到 App 時，只刪單憑時間就能確定用不到的，因為使用者可能正在寫日記，或剛從選檔畫面回來。App 沒有打開時不會檢查，到期的在下次打開時刪。

### 登入撐過關掉再打開

使用者按「登入」後，App 記住是哪個帳號，並用 Google 的 ID Token 跟後端換一張 App 自己的通行證存在手機上。之後打開 App 直接是登入狀態，不靠 Google 的靜默登入決定有沒有登入；只有按「登出」才登出。通行證失效時，雲端硬碟照常能用，只有用到後端的功能要再按一次登入。

手機上的資料屬於第一個在這支手機登入的帳號，換別的帳號登入會被擋下。按「登出」時，App 先登出、停下同步，再刪掉手機上的資料（`lib/services/account_wipe.dart`）；雲端硬碟裡的不動，同一個帳號再登入可以從雲端取回。刪除前會先同步並說明哪些資料只在這支手機上；登入已過期時只登出、不刪除。

### 圖片與影片

- 圖片從相簿選進來時轉正、去掉 EXIF（包含拍攝地點），縮到畫面高度的 1/3。
- 影片最長 2 分鐘，用 Media3 Transformer 剪長度並縮成跟圖片一樣的大小，不保留拍攝地點；第一個畫面存成封面圖，所以顯示日記不用先下載影片。Media3 的版本只寫在 `android/build.gradle.kts` 一個地方，App 自己的程式和 `video_player` 用同一版。
- 檢視日記時點開的圖片與影片，可以複製一份到相簿的「全心日記」，檔案一個位元組都不改。Android 10 起這不用權限，所以由 `AlbumChannel.kt` 直接寫進系統的媒體庫，不用套件。複製出去的那一份跟 App 分開，App 不會刪它。

### 從網路來的東西都有上限

- **強制更新的下載網址**由後端提供，但 App 只開官方網站或這個 repo 的 Release 頁面；其他網址一律不開，就算後端被入侵也一樣。被強制更新擋住時，仍然可以先匯出日記。
- **字體**從字體清單下載：邊下載邊解壓、算 SHA-256，超過 64 MB 就中止，雜湊對得上才留下。
- **意見回饋**只在使用者按「確認送出」後才送；附上的記錄檔會遮掉 email、token 這類內容，整包有大小上限。

### 檔案結構

| 路徑 | 內容 |
|---|---|
| `lib/core/` | 限制常數、日期（台灣時間）、文字規則、記錄檔 |
| `lib/data/` | drift 資料庫（日記、草稿、設定）與 `Store` |
| `lib/domain/` | 日記內文（Quill Delta）、搜尋與篩選、月曆格子、字體清單 |
| `lib/services/` | 登入、後端呼叫、每日檢查、雲端同步、匯出匯入與加密、字體、圖片、影片、意見回饋、暫存區清理 |
| `lib/ui/` | 頂部列與頁籤、行事曆、篩選、搜尋、日記畫面（新建／檢視／編輯）、設定、強制更新畫面 |
| `android/.../AlbumChannel.kt` | 把圖片與影片複製到手機相簿 |
| `android/.../VideoChannel.kt` | 影片的 Android 程式：系統相簿選擇器、剪長度與縮小、取單一畫面 |
| `test/`、`integration_test/` | 單元與畫面流程測試；影片的整合測試 |

### 已知限制

- 只有 Android。
- 還沒上架 Google Play，APK 從網站下載，第一次安裝要允許「安裝不明應用程式」。
- 影片的 Android 程式單元測試碰不到，要在模擬器上跑整合測試。

---

# 架設 SOP / Setup Guide

## Part A. 本機建置與測試

### 1. 準備工具

- Flutter：版本釘在 `pubspec.yaml`（`environment.flutter`），請裝同一版；`.fvmrc` 寫的是同一版，用 FVM 的話可以直接照它切換。
- Android SDK 與一個 Android 模擬器（Android Studio 裝好就有）。
- 影片的整合測試另外需要 `ffmpeg` 與 `adb`。

### 2. 取得套件、產生資料庫程式

```bash
flutter pub get
dart run build_runner build
```

第一次，以及改過 `lib/data/database.dart` 之後，都要跑 `build_runner`。

### 3. 跑測試

```bash
flutter test
```

單元測試與畫面流程測試，資料庫用記憶體裡的 SQLite，不需要手機或網路。

### 4. 影片的整合測試（只在模擬器上跑）

```bash
flutter build apk --debug
adb -s emulator-5554 install -r build/app/outputs/flutter-apk/app-debug.apk
tool/video_samples.sh emulator-5554
flutter test integration_test/video_channel_test.dart -d emulator-5554
```

- **不要對著裝了正式版的手機跑。** `flutter test` 遇到簽章不同的 App 會先移除再安裝測試版，結束後也會移除 App；App 一移除，手機上的日記就沒了。電腦同時接著手機時，每個指令都要指定模擬器（`-s`／`-d`）。`tool/video_samples.sh` 遇到不是模擬器的裝置會直接停下來。
- 模擬器要用主機的顯示卡（`emulator -avd <名稱> -gpu host`）：影片縮小用到 OpenGL，純軟體繪圖會慢到逾時。

### 5. 連到別的後端（選用）

後端網址與 Google 用戶端 ID 寫在 `lib/core/env.dart`，都不是秘密。要接測試用的後端時，建置時加：

```bash
flutter run --dart-define=AMD_API_BASE=<後端網址> --dart-define=AMD_WEB_CLIENT_ID=<用戶端 ID>
```

## Part B. 打包正式版

1. 準備簽章金鑰，在 `android/key.properties` 寫金鑰檔的位置與密碼。這個檔案和金鑰檔都不進 git。
2. 打包：

   ```bash
   flutter build apk --release
   ```

3. 沒有 `android/key.properties` 時，正式版建置會直接失敗，避免用除錯金鑰簽的 APK 被裝到別人的手機上。只想在自己的模擬器試正式版時，可以設 `AMD_ALLOW_DEBUG_SIGNING=1`。
4. 產出在 `build/app/outputs/flutter-apk/app-release.apk`。放到網站下載的步驟，見 `all-mo-diary-web` 的 README。

---

# English

## all-mo-diary — Android App

A one-entry-a-day diary app for Android (Flutter). Diaries stay on the phone, with an optional backup to the user's own Google Drive. This document has two independent parts; read whichever you need:

- **[Project Report](#project-report)**: what the app does, where the data lives, and why it is designed this way
- **[Setup Guide](#setup-guide)**: building, testing and packaging a release locally

The two parts are deliberately separate; the report is background, the guide is the manual.

---

## Project Report

### What This Is

Write one diary entry a day, add images and videos, note the day's mood, and find old entries through the calendar and search. It works without an account; signing in with Google adds cloud backup, export and import, and feedback.

### Architecture

```
all-mo-diary/                    ← meta repo, not deployed
├── all-mo-diary-app/            ← this repo, the Flutter Android app
├── all-mo-diary-web/            ← website and admin console (GitHub Pages)
└── router-backend/              ← shared backend (Render); the all-mo-diary API is under /all-mo-diary
```

The app uses the backend for four things only: a once-a-day check (forced-update threshold, announcement, font list), feedback, trading a Google sign-in for the app's own pass, and converting the format when an old export file is imported. Only that last one sends diary text to the backend, which converts it and keeps nothing.

### Diaries Stay With the User

- Diaries live in a database on the phone (drift / SQLite).
- Cloud backup goes to the user's own Google Drive: diaries in the app's hidden area (`drive.appdata`), images and videos in a visible "全心日記" folder so photos survive a lost phone. Drive permissions are requested only when the user turns the matching switch on.
- Deleting leaves a marker so another phone can't sync a deleted diary back; nothing on a phone is deleted until the cloud step it depends on has verifiably succeeded.
- The switch that stores images and videos in the cloud exists to save the phone's space, so once one is uploaded and checked, the phone no longer keeps it for good. What was just added or looked at stays in the cache folder until nobody has looked at it for 7 days, so that a diary just written needn't be downloaded again; what nobody has looked at for longer than that (old images when the switch is turned on) is deleted as soon as it is checked. Looking at one later downloads it again; offline it can't be shown. "Checked" means that the MD5 Drive reports at that moment is that of the phone's file: when Drive reports none, or the user has deleted the file from their own Drive, the phone's copy stays (and in the second case uploads again).
- "Save images and videos to cloud" can only be turned on after "Sync diaries to cloud", and the latter can't be turned off while the former is on. Any phone may clear images and videos from Drive that no diary uses, and only a phone that has every diary can tell which those are.
- After the first successful sync of each day, and every time the user presses "Sync now", the app compares the images and videos in Drive with all diaries. One that no diary uses, uploaded at least 7 days ago, goes to Drive's trash; one still used but in the trash is taken out; one still used but missing is uploaded again by a phone that has it. Only files this phone has seen in a synced diary are cleared: others may belong to a phone whose diaries aren't synced (up to 2.2.1 images could be turned on alone). On a day when any diary can't be read, nothing is compared.
- An image or video taken out of a diary before it was uploaded stays on the phone for 7 more days if the diary's text had already reached the cloud: another phone may be keeping the version that has it, and this is the only copy.
- Turning "Save images and videos to cloud" off first tells how much there is to download, and takes effect only once everything is back on the phone. Without enough room, what was downloaded this time is deleted and the switch stays on; when the connection drops, progress is kept for the next try.
- Images upload a few at a time, and a video goes alone in large pieces, so the time isn't mostly spent waiting for Drive's answers. After an import, images and videos upload in the background; the import doesn't wait for them. A setting, off by default, keeps image and video uploads for Wi‑Fi: on mobile data they stay on the phone and go up once it is on Wi‑Fi; diary text and downloads are not affected.

### The Export File Is Encrypted as a Whole

Export packs every diary, image and video into one file in the user's Drive, encrypted with AES-256-GCM in 1 MiB segments: replacing, reordering or cutting off any segment makes it undecryptable. The key lives in the app's hidden Drive area, out of our reach, so only the same Google account can import the file. The file name carries no personal information.

Large files (an export, a video) go up in pieces. There is no limit on how long that takes, only on how long nothing moves. When the connection breaks or the phone changes networks, the app asks Drive how much it has and sends the rest over a new connection (`lib/services/resumable_upload.dart`). The resumable upload of Google's library isn't used: it only tries again when the server answers with an error, and a broken connection ends it. The screen stays on during an export or import, because some phones stop an app once the screen goes off; the export page shows which step it is on and how far it is. Images that are only in the cloud come down six at a time and go into the file one after another; videos come one at a time.

While it exports, imports, gets diaries back from the cloud or uploads a lot, the app runs a foreground service (`WorkService.kt`, `lib/services/work_notice.dart`), so the work finishes with another app in front or the screen off; without it the phone soon cuts the app's network. Android wants a notification for such a service, so the user is asked for that permission when they start such work themselves; without it the work finishes all the same. Swiping the app away from the recent apps ends the work, and so do more than six hours a day from Android 15 on.

Import also takes a "transfer package": a zip with the same contents, not encrypted, made on a computer to bring diaries from another app. The app itself never exports one.

**Format versions**: the file's `data.json` carries a format version, counted apart from the app version (1 is app 1.0.0, 2 added videos from 1.1.0, 3 added each diary's mood from 2.0.0). A file newer than the app can't be imported and the user is asked to update; for an older file the app sends only `data.json` (no images or videos) to the backend, which converts it one version at a time (1→2→3) and keeps nothing. That needs sign-in and a network, five times a day per account. Each version's field rules, converters and samples live in router-backend's `apps/all_mo_diary/export_formats/`; the latest sample is also `test/fixtures/export_v3.json` here, and a test checks the export matches it. A format change touches both sides (the steps are at the top of that folder's `__init__.py`).

Several files can be picked at once and are imported one after another. A file that can't be imported (damaged, exported by another account, not an export) is left out on its own while the others still come in, and the end lists what was left out and why. When the phone already has another diary on the same day, each file is asked about separately.

### Every Temporary File Has an End

The app itself deletes every kind of temporary file it leaves on the phone, after 7 days at the latest. Android only clears the cache folder when storage runs low or the app hasn't been opened for a long time, which is nothing to rely on.

Nor may a file being worked on be in the cache folder: when storage runs low, Android empties every app's cache folder about once a minute, also that of the app in use and files just written. So pictures waiting their turn, files to import, the working files of an export or import and half-finished downloads of images and videos are in a folder of the app's own (`files/work/`, not in the automatic backup). The cache folder only holds what can be downloaded again.

- **Picked files**: Android's file and image pickers don't hand the app the original: they give it a copy in the app's cache folder. It is moved to `files/work/` as soon as it is picked; a file being imported and the original of a picture added to a diary are removed as soon as they have been read. The user's own files are untouched.
- **Images and videos that are in the cloud** (just uploaded, or downloaded to be looked at): gone after 7 days without being looked at, but Drive is asked first whether it still has each one. When it doesn't, the phone holds the last copy: it becomes the phone's own again and uploads. While Drive can't be asked (offline, signed out, another account) the file stays until it can. They also go when the diary is deleted or the image is taken out of it; one not uploaded yet may stay up to 7 more days (see above).
- **Working files of an export or import**: gone when it is over. What an export downloads from the cloud is deleted once it is packed.
- **What is left when the app is closed half-way**: deleted the next time the app is opened; a half-finished download or video only after an hour without a change.
- **The usage log and crash texts**: 7 days.

When each is checked is in one place, `lib/services/housekeeping.dart` (except images and videos a diary still uses: Drive has to be asked, so they are part of a sync). Opening the app checks everything; returning to it from the background only deletes what is certain to be over by its age alone, because a diary may be open for editing, or the return may be the one from a picker. Nothing is checked while the app isn't open; what is due by then goes the next time it is.

### Sign-In Survives Closing the App

When the user taps "登入" (sign in), the app remembers the account and trades Google's ID token for the app's own pass, kept on the phone. Opening the app later starts signed in; Google's silent sign-in never decides whether the user is signed in, and only "登出" (sign out) signs out. If the pass expires, Drive keeps working; only the backend features ask for another tap on sign-in.

The data on the phone belongs to the first account that signed in on it; signing in with another account is refused. "登出" (sign out) signs out and stops the sync first, then deletes the phone's data (`lib/services/account_wipe.dart`); the user's Drive is left alone, and signing in with the same account brings everything back from the cloud. Before deleting, the app syncs once and says what exists only on this phone; with an expired sign-in it only signs out and deletes nothing.

### Images and Videos

- Images picked from the gallery are rotated upright, stripped of EXIF (including location) and scaled to a third of the screen height.
- Videos are at most 2 minutes, trimmed and scaled to the image size with Media3 Transformer, without location; the first frame is saved as a cover image, so a diary shows without downloading its videos. The Media3 version is set in one place only, `android/build.gradle.kts`, shared by the app's own code and `video_player`.
- Images and videos opened while viewing a diary can be copied to the phone's album (全心日記), byte for byte. From Android 10 on that needs no permission, so `AlbumChannel.kt` writes to the system's media store itself, without a package. The copy is separate from the app, which never deletes it.

### Everything From the Network Has a Limit

- **The forced-update download link** comes from the backend, but the app opens only the official website or this repo's Release pages; any other address is refused, even if the backend were compromised. A user blocked by a forced update can still export their diaries first.
- **Fonts** download from the font list: decompressed and hashed with SHA-256 while downloading, stopped past 64 MB, and kept only when the hash matches.
- **Feedback** is sent only after the user taps "確認送出" (confirm); attached logs have e-mails and tokens masked, and the whole bundle has a size limit.

### File Structure

| Path | Content |
|---|---|
| `lib/core/` | Limits, dates (Taiwan time), text rules, logging |
| `lib/data/` | drift database (diaries, drafts, settings) and `Store` |
| `lib/domain/` | Diary content (Quill Delta), search and filters, calendar grid, font list |
| `lib/services/` | Sign-in, backend calls, daily check, cloud sync, export/import and encryption, fonts, images, videos, feedback, cache clean-up |
| `lib/ui/` | Top bar and tabs, calendar, filters, search, diary screens (new / view / edit), settings, forced-update screen |
| `android/.../AlbumChannel.kt` | Copies images and videos to the phone's album |
| `android/.../VideoChannel.kt` | The app's Android video code: system gallery picker, trimming and scaling, single frames |
| `test/`, `integration_test/` | Unit and screen-flow tests; video integration tests |

### Known Limitations

- Android only.
- Not yet on Google Play; the APK downloads from the website, and the first install asks to allow "install unknown apps".
- Unit tests can't reach the app's Android video code; it needs the integration tests on an emulator.

---

# Setup Guide

## Part A. Local build and tests

### 1. Tools

- Flutter: the version is pinned in `pubspec.yaml` (`environment.flutter`); install the same one. `.fvmrc` names the same version for FVM.
- The Android SDK and an Android emulator (they come with Android Studio).
- The video integration tests also need `ffmpeg` and `adb`.

### 2. Packages and generated database code

```bash
flutter pub get
dart run build_runner build
```

Run `build_runner` the first time and after every change to `lib/data/database.dart`.

### 3. Tests

```bash
flutter test
```

Unit and screen-flow tests, with an in-memory SQLite database; no phone or network needed.

### 4. Video integration tests (emulator only)

```bash
flutter build apk --debug
adb -s emulator-5554 install -r build/app/outputs/flutter-apk/app-debug.apk
tool/video_samples.sh emulator-5554
flutter test integration_test/video_channel_test.dart -d emulator-5554
```

- **Never run them against a phone with the release app.** `flutter test` removes an app with a different signature before installing the test build, and removes the app again at the end; removing the app deletes the diaries on the phone. With a phone also connected, name the emulator in every command (`-s` / `-d`). `tool/video_samples.sh` stops on any device that isn't an emulator.
- The emulator needs the host GPU (`emulator -avd <name> -gpu host`): video scaling uses OpenGL, and software rendering is slow enough to time out.

### 5. Another backend (optional)

The backend address and Google client ID are in `lib/core/env.dart`; neither is secret. To use a test backend, add at build time:

```bash
flutter run --dart-define=AMD_API_BASE=<backend address> --dart-define=AMD_WEB_CLIENT_ID=<client ID>
```

## Part B. Release build

1. Prepare a signing key and put the key file's location and passwords in `android/key.properties`. Neither this file nor the key file goes into git.
2. Build:

   ```bash
   flutter build apk --release
   ```

3. Without `android/key.properties` the release build fails, so a debug-signed APK can never end up on someone's phone. To try a release build on your own emulator only, set `AMD_ALLOW_DEBUG_SIGNING=1`.
4. The output is `build/app/outputs/flutter-apk/app-release.apk`. Publishing it on the website is in the `all-mo-diary-web` README.
