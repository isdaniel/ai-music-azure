# AI Music on Azure

輸入一句想法，自動產生**歌詞與風格標籤**（Azure OpenAI），再用 **ACE-Step v1.5** 在 Azure 的 GPU 上生成整首歌，最後把 **MP3** 下載到你的電腦。

```bash
bash infra/song.sh "一首關於夜晚的輕柔搖籃曲" -d 240        # bash / Git Bash
```
```powershell
.\infra\song.ps1 "a gentle lullaby about the night" -Duration 240      # PowerShell 5.1 / 7
```

## 目錄

1. [先決條件](#先決條件)
2. [快速開始（3 步驟）](#快速開始3-步驟)
3. [指令說明：song 與 lyrics](#指令說明song-與-lyrics)
4. [歌詞：Azure OpenAI](#歌詞azure-openai)
5. [輸出檔案與時間](#輸出檔案與時間)
6. [架構與資源](#架構與資源)
7. [疑難排解](#疑難排解)
8. [進階與舊版腳本](#進階與舊版腳本)
9. [實驗紀錄與已知限制](#實驗紀錄與已知限制)
10. [專案結構](#專案結構)

## 先決條件

| 需要 | 說明 |
|---|---|
| Azure 訂閱 | 需要能建立資源，並且在 **swedencentral** 有 Serverless GPU（T4）配額（支援 GPU 的區域：westus3、australiaeast、swedencentral）|
| [Azure CLI](https://aka.ms/installazurecli) | 先 `az login` |
| Python 3.8+ | 只用標準函式庫，不用 `pip install`。`song`／`lyrics` 的核心是 `infra/songcli.py` |
| Windows：Git Bash **或** PowerShell | 兩邊指令效果相同。實測：bash 與 Windows PowerShell 5.1 都完整跑過「想法 → MP3」；PowerShell 7 只測到「寫歌詞」與設定載入 |
| （歌詞用）一個 Azure OpenAI／AI Foundry 的聊天模型部署 | 沒有也能用，見 [歌詞：Azure OpenAI](#歌詞azure-openai) |

## 快速開始（3 步驟）

```bash
az login                                  # 1) 登入 Azure
bash infra/deploy.sh                      # 2) 一次性建置：資源、映像、GPU Job（約 15–25 分鐘，可重複執行）
bash infra/song.sh "a gentle lullaby about the night" -d 60     # 3) 產生歌曲
```
PowerShell 版本：
```powershell
az login
.\infra\deploy.ps1
.\infra\song.ps1 "a gentle lullaby about the night" -Duration 60
```
> 若 PowerShell 顯示「因為這個系統上已停用指令碼執行」：`powershell -ExecutionPolicy Bypass -File .\infra\song.ps1 ...`，或 `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`。

第 3 步會依序：**LLM 寫歌詞與風格標籤 → 啟動 GPU Job 生成 → 下載 MP3**。完成後輸出在 `output/<時間>-<主題>/`。

每次執行都要等 GPU 節點啟動與拉取大映像（約 6 分鐘），所以一首歌從頭到尾約 13 分鐘（見[輸出檔案與時間](#輸出檔案與時間)）。

## 指令說明：song 與 lyrics

| 目的 | bash | PowerShell |
|---|---|---|
| 想法 → 歌詞 → 歌曲 → MP3 | `bash infra/song.sh "想法" [選項]` | `.\infra\song.ps1 "想法" [參數]` |
| 只寫歌詞與標籤（不用 GPU，約 20 秒）| `bash infra/lyrics.sh "想法" [選項]` | `.\infra\lyrics.ps1 "想法" [參數]` |
| 一次性建置 | `bash infra/deploy.sh [--legacy] [--rebuild]` | `.\infra\deploy.ps1 [-Legacy] [-Rebuild]` |
| 下載已生成的歌曲（blob 名稱）| `bash infra/fetch-song.sh <blob> [out]` | `.\infra\fetch-song.ps1 <blob> [out]` |

### 常用範例

```bash
bash infra/song.sh "a gentle lullaby about the night"                   # 60 秒，LLM 寫歌詞（英文）
bash infra/song.sh "一首關於夜晚的輕柔搖籃曲" -d 240                      # 4 分鐘，中文歌詞（自動偵測語言）
bash infra/song.sh "rainy day lofi" --instrumental -d 120               # 純配樂
bash infra/song.sh "night song" -n 3                                    # 同一組歌詞產生 3 個版本（不同種子）挑一首
bash infra/song.sh "bedtime song" -f my-lyrics.txt -s "acoustic guitar" # 用你自己的歌詞
bash infra/lyrics.sh "一首關於夜晚的輕柔搖籃曲" -d 240 -o my-song          # 先只看歌詞，改好再生成（見下）
bash infra/song.sh "night lullaby" -f my-song/lyrics.txt -s "$(cat my-song/caption.txt)"
```
```powershell
.\infra\song.ps1 "a gentle lullaby about the night"
.\infra\song.ps1 "a calm night lullaby" -Duration 240 -Language zh
.\infra\song.ps1 "rainy day lofi" -Instrumental -Duration 120
.\infra\song.ps1 "night song" -Count 3
.\infra\song.ps1 "bedtime song" -LyricsFile .\my-lyrics.txt -Style "acoustic guitar"
```

### 選項對照

| bash | PowerShell | 說明 | 預設 |
|---|---|---|---|
| `"想法"`（位置參數）| `-Idea`（第 1 個位置參數）| 一句話想法，任何語言 | — |
| `-d`, `--duration` | `-Duration` | 長度（秒）10–600 | 60 |
| `-l`, `--lyrics` | `-Lyrics` | 自備歌詞（不呼叫 LLM 寫歌詞）| — |
| `-f`, `--lyrics-file` | `-LyricsFile` | 從 UTF-8 檔讀歌詞 | — |
| `-s`, `--style` | `-Style` | 額外風格標籤（英文），如 `acoustic guitar, warm` | — |
| `-L`, `--language` | `-Language` | 歌詞語言 `en`/`zh`/`ja`/`ko`… | 由想法偵測 |
| `--instrumental` | `-Instrumental` | 純配樂，無人聲 | 關 |
| `--no-llm` | `-NoLlm` | 不呼叫 Azure OpenAI（需自備歌詞或純配樂）| 關 |
| `-n`, `--count` | `-Count` | 一次生成幾個候選（不同種子），1–8 | 1 |
| `--seed` | `-Seed` | 第一個種子（會印出，方便重現）| 隨機 |
| `--model turbo\|sft` | `-Model` | `turbo` 快（預設）；`sft` 較慢、細節較多 | turbo |
| `--no-lm` | `-NoLm` | 關閉 ACE-Step 的 LM 規劃器，模型只照你給的標籤／歌詞／BPM | 關 |
| `--bpm` | `-Bpm` | 強制速度（預設採用 LLM 依情緒建議的 BPM，並約束 LM）| LLM 建議值 |
| `--lossless` | `-Lossless` | 下載 WAV 而非 MP3（慢很多）| 關 |
| `--lyrics-only` | `-LyricsOnly` | 只寫歌詞與標籤，不生成 | 關 |
| `-o`, `--out` | `-Output` | 輸出資料夾 | `output/<時間>-<主題>` |
| `--open` | `-Open` | 完成後開啟資料夾（Windows）| 關 |

`-h`／`--help` 可看完整說明。

## 歌詞：Azure OpenAI

`song`／`lyrics` 用 Azure OpenAI 把你的想法擴寫成**英文風格標籤（caption）＋分段歌詞＋BPM**。提示詞內建了 ACE-Step 官方建議（段落標籤、每行 6–10 音節、單一核心意象、歌詞與標籤情緒一致…）。

**自動尋找：** 在目前訂閱中找第一個可用的聊天部署（偏好 gpt-5.x → gpt-4.1 → gpt-4o…），並印出使用了哪一個。使用 **Entra 登入（免金鑰）**，所以你的帳號需要該資源的 *Cognitive Services OpenAI User*（或 *Azure AI User*）角色，否則會看到 401／403。

**指定特定的資源：**
```bash
export AI_ENDPOINT="https://<你的資源>.openai.azure.com"
export AI_MODEL="<部署名稱>"                      # 例如 gpt-5.4
```
```powershell
$env:AI_ENDPOINT = "https://<你的資源>.openai.azure.com"; $env:AI_MODEL = "<部署名稱>"
```
**檢查是否可用：** `python infra/songcli.py check`（`deploy` 結尾也會自動檢查）。

**沒有 Azure OpenAI 時**，仍可使用：
- 自備歌詞：`-f my-lyrics.txt`（或 `--lyrics`），標籤用你的想法加 `-s`；
- 純配樂：`--instrumental --no-llm`；
- 或先建立一個（以下指令**我沒有實際執行過**，屬參考；模型與區域的可用性請先用 `az cognitiveservices model list -l <區域>` 確認）：
  ```bash
  az cognitiveservices account create -n <名稱> -g <資源群組> -l swedencentral --kind OpenAI --sku S0 --custom-domain <名稱>
  az cognitiveservices account deployment create -n <名稱> -g <資源群組> --deployment-name gpt-4-1-mini \
     --model-name gpt-4.1-mini --model-version 2025-04-14 --model-format OpenAI --sku-name Standard --sku-capacity 10
  az role assignment create --assignee <你的 objectId> --role "Cognitive Services OpenAI User" --scope <資源 ID>
  ```
> 隱私：你的想法與歌詞會送到你**自己訂閱內**的 Azure OpenAI 資源；啟動時會印出實際使用的資源名稱。

## 輸出檔案與時間

```
output/20261205-101500-a-gentle-lullaby/
├── song_s48213.mp3        ← 歌曲（192 kbps MP3；檔名的數字是種子）
├── lyrics.txt             ← 實際使用的歌詞
├── caption.txt            ← 實際使用的風格標籤
├── brief.json             ← LLM 的完整輸出（標題、BPM、語言…）
└── info.json              ← 參數、種子、耗時、blob 名稱
```
`output/` 已在 `.gitignore`，不會被提交。

**時間**（實測於 T4、Serverless GPU）

| 階段 | 實測時間 |
|---|---|
| LLM 寫歌詞 | 約 20 秒 |
| GPU 節點啟動 + 拉取映像（容器開始執行之前）| **約 6 分鐘**（最大的等待來源）|
| 載入模型（下載約 13–17 秒 + LM／DiT 初始化約 40 秒）| 約 1 分鐘 |
| 生成 60 秒歌曲（turbo + LM）| 約 70 秒／首（240 秒歌曲約 4 分鐘；sft 約 90 秒／首）|
| 日誌匯入 + 下載 MP3 | 約 1 分 40 秒／首（目前依序下載）|
| **合計** | 1 首 60 秒約 **13 分鐘**；2 首約 **16–17 分鐘** |

- `-n 3` 在**同一次** GPU 執行內產生 3 個版本，6 分鐘的啟動成本只付一次，每多一首只多約 70 秒生成加 1 分 40 秒下載；
- GPU 只在 Job 執行時計費，閒置為 0；ACR 與私有端點有小額固定費用。實際費用請看 Azure 成本分析。

## 架構與資源

```
 你的電腦                                        Azure (swedencentral)
 ┌──────────────┐  1 想法   ┌────────────────┐
 │ song.sh/.ps1 │──────────►│ Azure OpenAI   │ 歌詞 + 標籤 + BPM（Entra 驗證）
 │  songcli.py  │◄──────────│ (gpt-5.x 等)   │
 │              │           └────────────────┘
 │              │  2 啟動   ┌─────────────────────────────────────────────┐
 │              │──────────►│ VNet (私網)                                 │
 │              │           │  Container Apps 環境（internal-only）       │
 │              │           │   job-aimusic-gen  ── GPU T4，閒置縮到 0 ──┐│
 │              │           │      ACE-Step v1.5：LM 規劃 + DiT + VAE    ││ 寫入（Managed Identity）
 │              │           │   job-aimusic-fetch ── 讀 blob 印到日誌 ───┤▼
 │              │           │  Private Endpoint ──► Storage（公網關閉）   │ songs/<日期>/*.mp3 *.wav
 │              │           └─────────────────────────────────────────────┘
 │              │  3 讀日誌 ┌────────────────┐
 │              │◄──────────│ Log Analytics  │  SONG_DONE（結果）／B64 分段（MP3 內容）
 └──────────────┘           └────────────────┘
```


| 資源 | 預設名稱 | 用途 |
|---|---|---|
| Resource Group | `rg-aimusic-test` | 全部資源；刪除即全部清除 |
| VNet + 2 子網 | `vnet-aimusic` | `snet-cae`、`snet-pe` |
| Storage Account（私有）| `saaimusic<後綴>` | 存歌曲，container `songs` |
| Private Endpoint + Private DNS | `pe-saaimusic<後綴>` | VNet 內存取 Blob |
| Container Registry | `acraimusic<後綴>` | 映像（`az acr build`，不需本機 docker）|
| Managed Identity | `id-aimusic` | 拉映像、讀寫 Blob（無金鑰）|
| Container Apps 環境 | `cae-aimusic` | VNet 整合，含 `gpu-t4` profile |
| Job `job-aimusic-gen` | | GPU 歌曲生成器（逾時 60 分鐘）|
| Job `job-aimusic-fetch` | | 下載輔助（CPU）|
| Log Analytics | 自動建立 | 日誌；結果與下載資料都靠它 |

### 資源名稱與後綴

ACR 與 Storage 的名稱是**公開 DNS**（`*.azurecr.io`、`*.blob.core.windows.net`），Azure 要求**全球唯一**，所以帶一個後綴；其他資源只需在資源群組內唯一。腳本**不需要你設定任何東西、也沒有狀態檔**：

1. 設定了環境變數 `ACR`／`SA`（或 `SUFFIX`）就用它；
2. 否則使用資源群組內**已存在**、名稱以 `acraimusic`／`saaimusic` 開頭的資源（任何後綴都可以）；
3. 全新部署才使用「訂閱 ID 的雜湊前 6 碼」（同一訂閱得到固定名稱，bash 與 PowerShell 算出的值一致）。

其他可用環境變數：`LOC`（區域）、`RG`、`ENV_NAME`、`IDENTITY`、`GEN_JOB`、`FETCH_JOB`、`IMG_V15`、`IMG_BASE`（見 `infra/config.sh`／`config.ps1`）。

## 疑難排解

| 現象 | 原因與處理 |
|---|---|
| `job 'job-aimusic-gen' not found` | 還沒做一次性建置：`bash infra/deploy.sh` |
| `not logged in to Azure` | `az login` |
| `$'\r': command not found`／腳本語法錯誤 | 檔案被 git 轉成 CRLF。倉庫已加 `.gitattributes`（`*.sh`、`Dockerfile*`、`*.py`… 強制 LF）；若仍發生：`git add --renormalize .` 後重新 checkout |
| LLM 401／403 | 帳號缺少該 Azure OpenAI 資源的 *Cognitive Services OpenAI User* 角色 |
| `no Azure OpenAI deployment found` | 見[歌詞：Azure OpenAI](#歌詞azure-openai)；或自備歌詞／`--instrumental` |
| 一直停在 `waiting for log ingestion` | Log Analytics 匯入有 1–3 分鐘延遲，腳本會自動重試至 15 分鐘 |
| PowerShell 無法執行腳本 | `powershell -ExecutionPolicy Bypass -File ...` 或 `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` |
| `python` 指令打開 Microsoft Store | 安裝 Python 3.8+（python.org），或在「應用程式執行別名」關閉 python.exe 的別名 |
| Windows 錯誤：命令列太長 | 歌詞極長時超過 cmd.exe 的 8191 字元上限；縮短歌詞（60 秒約 8 行、240 秒約 30 行就足夠）|
| Git Bash 把 `/subscriptions/...` 當路徑 | 已在 `config.sh` 設定 `MSYS_NO_PATHCONV=1`；請透過 `infra/*.sh` 執行 |
| 想看 GPU Job 日誌 | `az containerapp job execution list -n job-aimusic-gen -g <RG> -o table`，再查 Log Analytics 的 `ContainerAppConsoleLogs_CL` |
| 生成失敗（GPU 記憶體）| 生成程式會把峰值記憶體寫進日誌（`MEM[...]`）。T4 的 16 GB 上，240 秒歌曲峰值約 13.9 GB；更長的歌**未測試** |

## 進階與舊版腳本

- **清除全部資源**：`bash infra/cleanup.sh`／`.\infra\cleanup.ps1`（PowerShell 版會要你輸入資源群組名稱確認）。
- **重新建置映像**（改了 `app/*.py` 之後）：`bash infra/deploy.sh --rebuild`／`.\infra\deploy.ps1 -Rebuild`。`deploy` 預設會略過 ACR 已有的標籤。
- **A/B 實驗**：`bash infra/ab-v15.sh -v "turbo_pure,sft_pure" -S "42,43,44" -b 70 -d 60` 在同一個 Job 內比較多組設定（見[實驗紀錄](#實驗紀錄與已知限制)）。
- **舊版（v1）腳本**：`generate-song.sh`／`.ps1`（ACE-Step v1 人聲＋MusicGen 純配樂）、`run-test.*` 與每日排程 Job。需要 `deploy --legacy`（`-Legacy`）建立 v1 映像與 `job-aimusic-daily`。**MusicGen 權重為 CC-BY-NC（非商用）**；新流程不使用它。

## 實驗紀錄與已知限制

**授權（查自 Hugging Face 模型卡；商用前仍請自行做法務確認）**：ACE-Step v1.5 權重為 **MIT**；v1 為 Apache-2.0；MusicGen 為 CC-BY-NC（非商用）。

**為什麼用 v1.5：** 實測與 v1 比較，v1.5 聽感明顯較好，且快很多（60 秒歌曲：v1 約 6–8 分鐘 → v1.5 turbo 約 37 秒，皆不含下載模型）。

| 設定 | 60 秒歌曲耗時（T4，不含下載）|
|---|---|
| v1（舊）| 約 6–8 分鐘 |
| v1.5 turbo（無 LM）| 約 17–21 秒 |
| v1.5 turbo + LM | 約 37–65 秒 |
| v1.5 sft（50 步）| 約 72–91 秒 |

**T4 必須用 float32（已內建修正）：** ACE-Step v1.5 在 Turing 架構（算力 < 8.0，如 T4）會自動用 float16，生成時**輸出全為 NaN**（上游 issue #924、#927）。錯誤訊息建議的 `ACESTEP_DTYPE=float32` **無效**（程式碼只在錯誤文字中出現這個字串，沒有任何地方讀取它）。`generate_v15.py` 在初始化後把 DiT／文字編碼器／VAE 轉成 float32（`force_float32()`）。LM 使用 PyTorch 後端（vLLM 依賴 flash-attn，Turing 不支援；此點依官方文件設定，未實測 vLLM）。

**長度與記憶體（T4 16 GB）：** 240 秒歌曲（turbo + LM）成功；GPU 峰值 **13.89 GB**（保留 14.08／總計 16.70 GB），整首耗時 230 秒（LM 階段 2：152 秒、DiT：26 秒、VAE：27 秒）。**餘裕約 2.6 GB。** 60 秒歌曲的峰值為 13.65–14.00 GB，與 240 秒（13.89 GB）幾乎相同，表示峰值主要由模型權重決定、與長度關係不大；但**更長的歌（> 4 分鐘）與多批次同時生成仍未測試**。

**LM 規劃器的取捨：** 開啟（預設）時，LM 會改寫標籤並推算調性，通常讓整體更貼近描述，但**偶爾偏離你的意圖**（實測曾自行加入你沒要求的和聲）。**速度（BPM）**：未指定時 LM 的選擇波動很大（實測對輕柔搖籃曲出現過 61、68、75、111，甚至 150），所以預設改為**傳入 LLM 依情緒建議的 BPM**；依 ACE-Step 原始碼，使用者提供的 BPM 會約束 LM 的解碼（LM 只填補你沒給的欄位）。需要精準控制時用 `--no-lm`。

**客觀量測的侷限：** 響度、頻譜、節奏等指標量不出人聲與伴奏的融合、咬字、音準，**音質好壞仍要靠人耳判斷**。

**其他已知限制**
- **最大的等待是約 6 分鐘的 GPU 節點啟動與拉取映像**（模型下載本身只要十幾秒）。我沒有量測映像大小；縮小映像可能有幫助，但**尚未嘗試**。把模型打包進映像反而會讓映像更大，不建議。
- 上游專案更新很快，`Dockerfile.v15` **鎖定 commit `ca1e85f`**；模型本身仍從 Hugging Face 下載最新版（尚未固定 revision）。
- 資源群組內若有其他命名相符的 ACR／Storage，後綴探索會取第一個；需要時設 `ACR`／`SA` 明確指定。
- `--lossless` 的零件已分別驗證（WAV 下載 60 秒、SHA256 正確；分段拼接與格式不符時拒絕），但「長於 90 秒的歌曲 + `--lossless`」整條流程**沒有端到端跑過**。
- `deploy` 的「建置失敗自動重試」只做過語法檢查（無法刻意製造 Docker Hub 暫時性故障）；`deploy.ps1` 的實測只走到「等待映像建置」，之後的步驟由 `deploy.sh` 完整驗證。

## 專案結構

```
app/
  Dockerfile.v15      ACE-Step v1.5 映像（Python 3.11、uv sync --frozen、鎖定 commit）
  generate_v15.py     GPU 端：生成歌曲，上傳 WAV/MP3 並印出 SONG_DONE
  Dockerfile / fetch.py / generate.py      下載輔助與舊版 MusicGen（舊版）
  Dockerfile.vocal / requirements.txt      舊版 ACE-Step v1（--legacy）
infra/
  song.sh   song.ps1     想法 → 歌詞 → 歌曲 → MP3（主要入口）
  lyrics.sh lyrics.ps1   只寫歌詞與標籤
  deploy.sh deploy.ps1   一次性建置（可重複執行）
  songcli.py             核心實作（標準函式庫），上面的腳本都呼叫它
  config.sh config.ps1   資源名稱、Job、映像標籤（單一來源）
  _common.sh _common.ps1 共用函式
  fetch-song.* generate-song.* run-test.* ab-v15.sh cleanup.*   舊版／進階／清除
```
