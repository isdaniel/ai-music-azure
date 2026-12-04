# AI Music on Azure

每日批次 AI 音樂生成：**Container Apps Job（Serverless GPU T4，閒置縮到 0）→ MusicGen → 私有 Blob Storage**。
目前規模為「整個系統一天生成一首」。純配樂已實作，人聲模式（ACE-Step，含歌詞演唱）已實作並實測成功。

## 整體架構

```
            ┌───────────────────────── Azure (swedencentral) ─────────────────────────┐
            │  VNet vnet-aimusic (10.0.0.0/16)                                         │
            │  ┌────────────────────────────┐      ┌──────────────────────────────┐   │
 Cron       │  │ snet-cae (10.0.0.0/23)     │      │ snet-pe (10.0.2.0/27)        │   │
 02:00 UTC ─┼─►│ Container Apps Environment │      │ Private Endpoint (blob)      │   │
            │  │  └ Job: job-aimusic-daily  │─私網─►│        │                     │   │
            │  │     GPU T4 (scale to 0)    │      └────────┼─────────────────────┘   │
            │  └───────┬────────────────────┘               ▼                          │
            │          │ 拉映像 (AcrPull)        Storage Account (公網關閉)             │
            │          ▼                         └ container: songs/YYYY-MM-DD/*.wav   │
            │   Azure Container Registry         Private DNS: privatelink.blob...      │
            │   └ aimusic:v4                                                           │
            │  User-assigned Managed Identity：AcrPull + Storage Blob Data Contributor │
            └──────────────────────────────────────────────────────────────────────────┘
```

**流程：** 排程觸發 Job → 啟動 GPU 容器（冷啟動約數分鐘）→ 載入模型 → 依 `PROMPT`/`MODE`/`DURATION_SEC` 生成音訊 → 以 Managed Identity 經私網寫入 Blob → 容器結束、GPU 縮到 0（不計費）。

## 會建立的 Azure 資源（`deploy.sh`）

| 資源 | 名稱（預設）| 用途 |
|---|---|---|
| Resource Group | `rg-aimusic-test` | 所有資源容器，刪除即全部清除 |
| Virtual Network + 2 子網 | `vnet-aimusic` | `snet-cae`（委派給 Microsoft.App/environments）、`snet-pe`（Private Endpoint）|
| Storage Account | `saaimusic<SUFFIX>` | 存放生成音檔，公網關閉；container `songs` |
| Private Endpoint + Private DNS Zone | `pe-saaimusic<SUFFIX>`、`privatelink.blob.core.windows.net` | 讓 VNet 內經私網存取 Blob |
| Container Registry (Basic) | `acraimusic<SUFFIX>` | 存放映像，使用 `az acr build` 雲端建置 |
| User-assigned Managed Identity | `id-aimusic` | 拉映像與寫 Blob，無需金鑰 |
| Container Apps Environment | `cae-aimusic` | VNet 整合、workload profiles；含 Consumption-GPU-NC8as-T4 profile（`gpu-t4`）|
| Log Analytics Workspace | 自動建立 | 容器日誌 |
| Container Apps Job | `job-aimusic-daily` | 排程 Job，預設 `0 2 * * *`（UTC）|
| Container Apps Job（手動，測試用）| `job-aimusic-fetch` | 非 GPU，經私網讀 blob 並輸出 base64；需另外以 `az containerapp job create` 建立（見下方「取回音檔」）|

## 安裝與部署

**前置需求：** Azure CLI（含 `containerapp` 擴充，腳本會自動安裝）、Git Bash、已 `az login`，且訂閱在目標區域有 Serverless GPU（T4）配額。
Serverless GPU 僅部分區域支援（westus3、australiaeast、swedencentral）。

```bash
az login
az account set --subscription <SUBSCRIPTION_ID>

cd infra
# 可在 config.sh 調整 LOC / RG / CRON 等
bash deploy.sh              # 約 10~15 分鐘
bash run-test.sh            # 手動觸發一次
bash cleanup.sh             # 不用時刪除全部資源
```

`deploy.sh` 可重複執行（網路與 Private Endpoint 區塊已做存在檢查）。

### 資源名稱與後綴

ACR、Storage 的名稱必須**全 Azure 唯一**，所以名稱帶一個後綴（如 `acraimusic4821`）。後綴**自動且固定**，你不需要在執行腳本前先設定任何環境變數：

1. 專案根目錄的 `.suffix` 檔存在就讀它（內容如 `SUFFIX=4821`）；
2. 沒有就以「訂閱 ID 的雜湊前 6 碼」產生，並寫入 `.suffix`；
3. 進階：若環境變數 `SUFFIX` 有值，優先使用它。

同一個訂閱、沒有 `.suffix` 時，每次在任何機器上算出的名稱都一樣（訂閱雜湊）。

**`.suffix` 是本機部署狀態，已被 `.gitignore` 排除，不會進入 git。** 原因：ACR／Storage 名稱全 Azure 唯一，若把你的 `.suffix` 提交出去，別人部署時會撞到你的資源名稱。請把它留在部署用的那台電腦上；若遺失，腳本會改算出雜湊值，**對不上先前以其他後綴建立的資源**，此時請手動重建 `.suffix`（內容 `SUFFIX=<原後綴>`，可由 `az acr list -g <資源群組> -o table` 的名稱 `acraimusic<後綴>` 看出）。

### 不納入版本控制的檔案（`.gitignore`）
| 檔案 | 原因 |
|---|---|
| `infra/job.generated.yaml` | `deploy` 產生，內含訂閱 ID、資源 ID、Managed Identity Client ID |
| `.suffix` | 每個部署者各自的資源名稱後綴（本機狀態）|
| `.fetch_exec`、`.last_exec`、`.vocal_exec` | 手動執行時記錄的 execution 名稱（暫存）|
| `output/`、`*.wav`、`rows.json` | 下載的歌曲與解碼暫存 |
| `*.log`、`__pycache__/` | 日誌與 Python 快取 |

**歷史說明：為什麼早期版本需要 `export SUFFIX`？** 最初的 `config.sh` 用隨機數（`$RANDOM`）產生後綴，每支腳本各自 `source config.sh`，每次執行都會算出**不同**的名稱，於是 `deploy.sh`、`run-test.sh`、`cleanup.sh` 彼此找不到對方建立的資源。當時的解法是手動 `export` 一個固定值讓所有腳本一致。現在後綴改為固定來源（`.suffix` / 訂閱雜湊），這個手動步驟就不需要了。

## 如何輸入 Prompt 產生歌曲（使用方式）

部署完成後（`bash infra/deploy.sh`），用 `infra/generate-song.sh` 輸入 prompt 即可，腳本會：啟動 GPU Job → 等待完成 → 自動下載成 `.wav`。

```bash
cd C:/gitRepo/ai-music-azure/infra      # 在 Git Bash 執行；已 az login
```

### 範例

```bash
# 1) 人聲歌曲（有歌詞演唱）
bash generate-song.sh -m vocal \
  -p "energetic rock, anthemic, electric guitar, powerful drums, male vocal, 150 BPM" \
  -l "[verse]\nWake up the thunder, we rise with the sun\n\n[chorus]\nSing it out loud, we are alive" \
  -d 60

# 2) 歌詞放檔案（較長歌詞建議用這種）
bash generate-song.sh -m vocal -p "80s city pop, female vocal, dreamy" -f lyrics.txt -d 90

# 3) 純配樂（無人聲）
bash generate-song.sh -m instrumental -p "calm lofi piano, rainy night, 80 BPM" -d 30
```

完成後檔案在 `output/<檔名>.wav`（可用 `-o 路徑.wav` 指定）。

### 參數

| 參數 | 說明 | 預設 |
|---|---|---|
| `-m` | `vocal`（人聲歌曲，ACE-Step）或 `instrumental`（純配樂，MusicGen）| `instrumental` |
| `-p` | **Prompt（必填）**：音樂風格描述（曲風、樂器、情緒、BPM、人聲性別…）| — |
| `-l` | 歌詞文字（僅 vocal），換行寫成 `\n` | 內建範例歌詞 |
| `-f` | 歌詞檔案路徑（僅 vocal），與 `-l` 擇一 | — |
| `-d` | 歌曲長度（秒）| `30` |
| `-s` | 隨機種子（vocal；同 prompt 換種子會得到不同版本）| `42` |
| `-o` | 輸出檔路徑 | `output/<blob檔名>` |
| `-n` | 只生成、不下載（檔案留在 Blob，之後可用 `fetch-song.sh` 取回）| 關閉 |

### Prompt 與歌詞怎麼寫

- **Prompt = 風格標籤**，用逗號分隔的英文關鍵字效果最穩：`曲風 + 樂器 + 情緒 + 人聲 + BPM`，例如 `energetic rock, electric guitar, powerful drums, male vocal, 150 BPM`。
- **歌詞**要用結構標記分段：`[verse]`、`[chorus]`、`[bridge]`（ACE-Step 支援多語言，英文最穩；歌詞長度要與 `-d` 秒數相稱，太長會被擠壓、太短會有空白）。
- 純配樂模式（`instrumental`）沒有歌詞，`-l/-f` 會被忽略。

歌詞檔範例（`lyrics.txt`）：

```
[verse]
Wake up the thunder, we rise with the sun
Break every chain, the fight has begun

[chorus]
Sing it out loud, we are alive
Hearts on fire, we will survive
```

### 其他腳本

```bash
bash fetch-song.sh 2026-12-03/vocal-080339.wav          # 取回先前生成、存在 Blob 的歌曲
bash fetch-song.sh <blob名稱> mysong.wav                 # 指定輸出檔名
az storage blob ...                                      # 注意：Storage 公網關閉，本機無法直接列出/下載
```

### 預期時間與費用

- 純配樂約 4～5 分鐘；人聲 60 秒歌曲約 6～8 分鐘（含 GPU 冷啟動、模型載入；首次需下載模型）。
- 下載（取檔）因 Storage 為私網，需再花約 2～4 分鐘（一次性 CPU Job 讀取後經日誌回傳，檔案越大越久）。
- GPU 只在 Job 執行時計費。

### 常見問題

| 現象 | 處理 |
|---|---|
| 想換資源名稱後綴 | 編輯 `.suffix`（內容 `SUFFIX=xxxx`）；換了就會是一組全新資源，舊的要另外清理 |
| generation Failed | 用 Log Analytics 查日誌（見下方「已知問題」）；最常見為資源被重設導致 OOM，腳本已固定 `--cpu 8 --memory 56Gi` |
| 一直等不到日誌 | Log Analytics 匯入有數分鐘延遲，腳本會自動重試 |
| 想直接給客戶下載連結 | 目前 Storage 公網被政策關閉，需要另建下載 API 或申請例外 |

## PowerShell 版本（Windows 原生，免 Git Bash）

`infra\` 內每支 `.sh` 都有對應的 `.ps1`，功能相同，且與 bash 版**共用同一個 `.suffix`**（兩邊算出的資源名稱一致，可混用）。

**需求：** Windows PowerShell 5.1（Windows 內建）或 PowerShell 7+、Azure CLI、已 `az login`。

```powershell
cd C:\gitRepo\ai-music-azure\infra
.\generate-song.ps1 -Mode vocal `
  -Prompt "energetic rock, anthemic, electric guitar, powerful drums, male vocal, 150 BPM" `
  -Lyrics "[verse]\nWake up the thunder, we rise with the sun\n\n[chorus]\nSing it out loud, we are alive" `
  -Duration 60

.\generate-song.ps1 -Mode vocal -Prompt "80s city pop, female vocal" -LyricsFile .\lyrics.txt -Duration 90
.\generate-song.ps1 -Mode instrumental -Prompt "calm lofi piano, rainy night, 80 BPM" -Duration 30
.\fetch-song.ps1 2026-12-03/vocal-080339.wav            # 取回 Blob 內的歌曲
```

若出現「因為這個系統上已停用指令碼執行」，擇一處理：

```powershell
powershell -ExecutionPolicy Bypass -File .\generate-song.ps1 -Prompt "..."     # 只對這次執行放行
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned                             # 或永久設定（僅目前使用者）
Get-ChildItem .\*.ps1 | Unblock-File                                            # 若檔案是從網路下載來的
```

### bash 與 PowerShell 對照

| 用途 | bash | PowerShell |
|---|---|---|
| 部署 | `bash deploy.sh` | `.\deploy.ps1` |
| 生成並下載 | `bash generate-song.sh -m vocal -p "..." -l "..." -d 60` | `.\generate-song.ps1 -Mode vocal -Prompt "..." -Lyrics "..." -Duration 60` |
| 取回歌曲 | `bash fetch-song.sh <blob> [out.wav]` | `.\fetch-song.ps1 <blob> [out.wav]` |
| 手動觸發排程 Job | `bash run-test.sh` | `.\run-test.ps1` |
| 刪除全部資源 | `bash cleanup.sh` | `.\cleanup.ps1`（會要求輸入資源群組名稱確認；`-Force` 略過）|

參數對照：`-m`→`-Mode`、`-p`→`-Prompt`、`-l`→`-Lyrics`、`-f`→`-LyricsFile`、`-d`→`-Duration`、`-s`→`-Seed`、`-o`→`-Output`、`-n`→`-NoFetch`。

### PowerShell 版注意事項
- `-Lyrics` 可寫 `\n`，也可直接傳多行字串（here-string）；較長歌詞建議用 `-LyricsFile`。
- Prompt／歌詞中避免出現 `"`、`&`、`%`、`^`：`az` 在 Windows 是 `az.cmd`，這些字元可能被 cmd 吃掉或改寫。
- 檔案取回不需要 Python：PowerShell 版直接在腳本內重組 base64 並比對 SHA256。
- `deploy.ps1` 對已存在的 Job 會改走 `az containerapp job update --yaml`，而不是 `create`（這個更新路徑**尚未實測**；bash 版 `deploy.sh` 對已存在的 Job 沒做處理，重跑時預期會在最後一步失敗）。
- 兩支部署腳本都會建置純配樂與人聲兩個映像（`aimusic:v4`、`aimusic-vocal:v1`）。

## 設定生成內容

Job 的環境變數（`infra/job.template.yaml`）：

| 變數 | 說明 | 預設 |
|---|---|---|
| `MODE` | `instrumental`（純配樂，MusicGen，映像 `aimusic:v4`）或 `vocal`（人聲歌曲，ACE-Step，映像 `aimusic-vocal:v1`）| `instrumental` |
| `LYRICS` | 人聲模式歌詞，用 `[verse]`、`[chorus]` 標記，換行寫成 `\n` | 內建範例歌詞 |
| `SEED` / `INFER_STEPS` / `VOCAL_DTYPE` | 人聲模式：隨機種子 / 推論步數 / 精度 | `42` / `60` / `bfloat16` |
| `PROMPT` | 音樂風格描述 | `80s city pop, ...` |
| `DURATION_SEC` | 長度（秒）| `20` |

臨時以不同參數執行一次：

```bash
az containerapp job start -n $JOB -g $RG --image $ACR.azurecr.io/aimusic:v4 --container-name generator \
  --env-vars "PROMPT=energetic uplifting rock song, driving guitars" DURATION_SEC=30 \
  MODE=instrumental STORAGE_ACCOUNT=$SA CONTAINER=songs AZURE_CLIENT_ID=<identity clientId>
```

## 專案結構

```
app/generate.py      生成主程式（MODE 切換：instrumental=MusicGen、vocal=ACE-Step）
app/fetch.py         測試用：經私網讀取 blob 並以 base64 輸出到日誌
app/Dockerfile       純配樂映像（MusicGen）
app/Dockerfile.vocal 人聲映像（ACE-Step v1；因其固定 transformers==4.50.0，需獨立映像）
app/Dockerfile.v15   ACE-Step v1.5 實驗映像；app/generate_v15.py 為其執行程式
infra/config.sh      區域、名稱、排程
infra/deploy.sh      一鍵部署
infra/job.template.yaml  Job 範本（部署時產生 job.generated.yaml）
infra/generate-song.sh  輸入 prompt 生成並下載歌曲（主要使用入口）
infra/ab-v15.sh         ACE-Step v1.5 A/B 實驗（見「ACE-Step v1.5 實驗」）
infra/*.ps1             以上 bash 腳本的 PowerShell 版本（config / _common / deploy / generate-song / fetch-song / run-test / cleanup）
infra/fetch-song.sh     取回 Blob 內的歌曲
infra/assemble_wav.py   fetch 腳本使用的 WAV 重組與校驗工具
infra/run-test.sh    手動觸發
infra/cleanup.sh     刪除資源群組
```

## 取回音檔

因 Storage 公網被關閉（訂閱政策），**無法從本機直接下載或產生可用的 SAS 連結**（實測 HTTP 403）。
測試期間以一次性 Job 執行 `fetch.py`，把音檔 base64 輸出到日誌後在本機解碼。正式使用請改為 VNet 內的下載 API（Container App + Front Door），或向 IT 申請例外。

取檔已包成腳本：`bash infra/fetch-song.sh <blob名稱> [輸出檔]`（`generate-song.sh` 會自動呼叫）。
它會自動建立／更新 `job-aimusic-fetch`、執行、從 Log Analytics 取回依序號排列的 base64 資料、解碼並比對 SHA256（`infra/assemble_wav.py`）。

## 注意事項

- **授權：** MusicGen 權重為 CC-BY-NC（非商用），僅供測試；人聲用的 ACE-Step 程式為 Apache-2.0（模型權重授權商用前仍請自行確認）。
- **費用：** GPU 只在 Job 執行時計費（每次約 3~5 分鐘）；ACR、Private Endpoint 有小額固定費用。

## 人聲模式（ACE-Step）執行範例

```bash
az containerapp job start -n $JOB -g $RG --image $ACR.azurecr.io/aimusic-vocal:v1 --container-name generator --cpu 8 --memory 56Gi \
  --env-vars "MODE=vocal" "PROMPT=energetic rock, anthemic, electric guitar, male vocal, 150 BPM" \
  "LYRICS=[verse]\nWake up the thunder...\n\n[chorus]\nSing it out loud..." DURATION_SEC=60 \
  STORAGE_ACCOUNT=$SA CONTAINER=songs AZURE_CLIENT_ID=<clientId>
```
- 建置：`cd app && az acr build -r $ACR -t aimusic-vocal:v1 -f Dockerfile.vocal --no-logs --no-wait .`（`-f` 須在 app 目錄下執行）。
- T4 實測：60 秒歌曲約 6.5 分鐘（模型載入約 60 秒；首次需下載模型），輸出 48 kHz 立體聲 WAV（約 23 MB）。
- 每日排程 Job 預設仍是純配樂；若要排程人聲，改 `job.template.yaml` 的 image 與環境變數。

## ACE-Step v1.5 實驗（A/B 測試，尚未整合進 generate-song）

v1（目前預設）是 2025-05 的模型；官方在 2026-01-28 發布 **v1.5**（MIT，LM 規劃器 + DiT）。為了評估音質，另建了獨立的實驗流程，**不影響每日排程 Job 與 `generate-song`**：

| 檔案 | 用途 |
|---|---|
| `app/Dockerfile.v15` | v1.5 映像（Python 3.11、`uv sync --frozen`，**鎖定 commit `ca1e85f`**）|
| `app/generate_v15.py` | 一次跑多組設定（相同提示詞／歌詞／種子），各自上傳 WAV |
| `infra/ab-v15.sh` | 建立並執行實驗 Job `job-aimusic-exp`（T4、60 分鐘逾時）|

```bash
cd app && az acr build -r $ACR -t aimusic-v15:v2 -f Dockerfile.v15 --no-logs --no-wait .
cd ../infra && bash ab-v15.sh -d 60 -s 42 -t float32      # 結束後會列出 blob 名稱，再用 fetch-song.sh 取回
```

**T4 上的重要發現（已實測）**
- ACE-Step v1.5 在 Turing（算力 < 8.0，如 T4）會自動用 **float16**，生成時**全部輸出 NaN**（上游 issue #924、#927）。
- 錯誤訊息建議的 `ACESTEP_DTYPE=float32` **無效**：原始碼只在錯誤文字中出現這個字串，沒有任何程式讀取它。
- 有效的做法：`initialize_service` 之後把 DiT／文字編碼器／VAE 轉成 float32，並覆寫 `_get_vae_dtype`（見 `force_float32()`）。T4（16 GB）可容納，沒有 OOM。
- LM 在 T4 要用 PyTorch 後端（`V15_LM_BACKEND=pt`），vLLM 後端依賴 flash-attn，Turing 不支援（這點只是依官方說明設定，未實測 vLLM）。
- 每次執行都要重新下載約 10 GB 以上的模型（暫存碟不保留），所以一次 Job 內盡量跑完所有變體。

**第一輪結果（T4、60 秒、種子 42、英文輕柔提示詞＋輕柔歌詞）**

| 設定 | 耗時（不含下載）| 備註 |
|---|---|---|
| v1（對照）| 約 6–8 分鐘 | |
| v1.5 turbo | 約 37 秒 | 8 步 |
| v1.5 turbo + LM 音訊碼 | 約 65 秒 | |
| v1.5 sft | 約 91 秒 | 50 步 + CFG |

- 速度：v1.5 明顯更快。
- 頻譜：v1.5 的低頻（<150 Hz）佔比 17–37%（v1 最初基準為 71%，改好提示詞後為 30%）。
- **音質／人聲融合只能靠人耳判斷，客觀指標量不出來。**
- ⚠️ 第一輪的「nolm」組其實仍執行了 LM 第一階段（`use_cot_*` 預設為開），LM 會**改寫提示詞並推算 BPM／調性**（三組推算出 BPM 111／61／68），且改寫內容可能偏離需求（例如加入未要求的女聲和聲）。所以第一輪混雜了模型差異與 LM 隨機性，**不是乾淨的對照**；乾淨對照請用 `turbo_pure`／`sft_pure`（完全關閉 LM 改寫，見下一輪）。

## 已知問題與解法（Windows + Git Bash、MCAPS 訂閱）

- Storage 公網被強制關閉 → 使用 VNet + Private Endpoint。從本機無法列出 blob，請查 Job 日誌。
- Git Bash 會轉換 `/subscriptions/...` → `config.sh` 設定 `MSYS_NO_PATHCONV=1`。
- `az acr build` 串流日誌在 cp1252 下崩潰 → 使用 `--no-logs --no-wait` 並輪詢狀態。
- transformers 需要 PyTorch ≥ 2.6 → Dockerfile 使用 2.6.0 基底。
- `az containerapp job start --env-vars` 需同時帶 `--image`，且要重新指定 `--cpu 8 --memory 56Gi`，否則資源被重設導致 OOM（模型載入到一半就中止，無 traceback）。
- 日誌串流只保留尾端；完整日誌用 Log Analytics（`az extension add -n log-analytics`）。同一批日誌時間戳記相同，所以 `fetch.py` 每行帶序號並輸出 SHA256 供校驗。
- 查日誌：`az containerapp job logs show -n $JOB -g $RG --execution <name> --container generator --format json | grep -a uploaded`

## 實測紀錄

- 2026-12-03：Job 執行成功，輸出 `songs/2026-12-03/instrumental-070121.wav`。
- 2026-12-03：搖滾風格（150 BPM、30 秒）生成成功，`songs/2026-12-03/instrumental-072624.wav`，已取回為 `output/rock-energetic.wav`（SHA256 校驗通過）。
- 2026-12-03：人聲模式（搖滾、60 秒、英文歌詞）在 T4 上成功，`songs/2026-12-03/vocal-080339.wav`，已取回為 `output/rock-vocal.wav`（SHA256 校驗通過）。
