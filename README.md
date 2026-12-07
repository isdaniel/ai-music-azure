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
6. [架構與資源（Terraform）](#架構與資源terraform)
7. [管理資源：更新與一鍵清除](#管理資源更新與一鍵清除)
8. [費用估算](#費用估算)
9. [疑難排解](#疑難排解)
10. [實驗紀錄與已知限制](#實驗紀錄與已知限制)
11. [專案結構](#專案結構)

## 先決條件

| 需要 | 說明 |
|---|---|
| Azure 訂閱 | 需要能建立資源，並且在 **swedencentral** 有 Serverless GPU（T4）配額（支援 GPU 的區域：westus3、australiaeast、swedencentral）|
| [Azure CLI](https://aka.ms/installazurecli) | 先 `az login` |
| [Terraform](https://developer.hashicorp.com/terraform/install) ≥ 1.6 | 建立與管理所有 Azure 資源。Windows：`winget install Hashicorp.Terraform` |
| Python 3.8+ | 只用標準函式庫，不用 `pip install`。`song`／`lyrics` 的核心是 `infra/songcli.py` |
| Windows：Git Bash **或** PowerShell | 兩邊指令效果相同。實測：bash 與 Windows PowerShell 5.1 都完整跑過「想法 → MP3」；PowerShell 7 只測到「寫歌詞」與設定載入 |
| （歌詞用）一個 Azure OpenAI／AI Foundry 的聊天模型部署 | 沒有也能用，見 [歌詞：Azure OpenAI](#歌詞azure-openai) |

## 快速開始（3 步驟）

```bash
az login                                  # 1) 登入 Azure
terraform -chdir=infra/terraform init     # 2a) 第一次才需要
terraform -chdir=infra/terraform apply    # 2b) 一次性建置：先顯示計畫，輸入 yes 確認；實測約 18 分鐘（環境建立約 16 分鐘），可重複執行
bash infra/song.sh "a gentle lullaby about the night" -d 60     # 3) 產生歌曲
```
PowerShell 版本：
```powershell
az login
terraform -chdir=infra/terraform init
terraform -chdir=infra/terraform apply
.\infra\song.ps1 "a gentle lullaby about the night" -Duration 60
```
> 若 PowerShell 顯示「因為這個系統上已停用指令碼執行」：`powershell -ExecutionPolicy Bypass -File .\infra\song.ps1 ...`，或 `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`。

第 2 步建立的內容見[架構與資源（Terraform）](#架構與資源terraform)；用完要全部移除，一行指令：`terraform -chdir=infra/terraform destroy`。

第 3 步會依序：**LLM 寫歌詞與風格標籤 → 啟動 GPU Job 生成 → 下載 MP3**。完成後輸出在 `output/<時間>-<主題>/`。

每次執行都要等 GPU 節點啟動與拉取大映像（約 6 分鐘），所以一首歌從頭到尾約 11–13 分鐘（見[輸出檔案與時間](#輸出檔案與時間)）。

## 指令說明：song 與 lyrics

| 目的 | bash | PowerShell |
|---|---|---|
| 想法 → 歌詞 → 歌曲 → MP3 | `bash infra/song.sh "想法" [選項]` | `.\infra\song.ps1 "想法" [參數]` |
| 只寫歌詞與標籤（不用 GPU，約 20 秒）| `bash infra/lyrics.sh "想法" [選項]` | `.\infra\lyrics.ps1 "想法" [參數]` |
| 一次性建置／之後更新（Terraform）| `terraform -chdir=infra/terraform apply` | 同左（bash 與 PowerShell 指令相同）|
| **一鍵清除全部資源** | `terraform -chdir=infra/terraform destroy` | 同左（bash 與 PowerShell 指令相同）|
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
**檢查是否可用：** `python infra/songcli.py check`。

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
| 日誌匯入 + 下載 MP3 | 約 35 秒–1 分 10 秒／首（精簡的下載映像；目前依序下載）|
| **合計** | 1 首 60 秒約 **11–13 分鐘**（新環境實測 11 分 25 秒、11 分鐘）；2 首約 **16 分鐘** |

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


### 由 Terraform 建立的資源（`infra/terraform/`）

| 檔案 | 資源 | 預設名稱 | 用途 |
|---|---|---|---|
| `main.tf` | Resource Group | `rg-aimusic` | 全部資源；`terraform destroy` 刪除它 |
| | VNet + 2 子網 | `vnet-aimusic` | `snet-cae`（委派給 Container Apps）、`snet-pe` |
| | Storage Account（**私有**）| `saaimusic<雜湊>` | 存歌曲，container `songs`；公網關閉、只允許 Entra 驗證 |
| | Private Endpoint + Private DNS | `pe-saaimusic<雜湊>` | VNet 內存取 Blob |
| | Container Registry（Basic）| `acraimusic<雜湊>` | 映像 |
| | Managed Identity + 角色 | `id-aimusic` | `AcrPull`（拉映像）、`Storage Blob Data Contributor`（讀寫 Blob），無金鑰 |
| | Log Analytics | `log-aimusic` | 日誌；歌曲結果與下載資料都靠它（保留 30 天）|
| | Container Apps 環境 | `cae-aimusic` | VNet 整合、內部負載平衡；含 `Consumption` 與 `gpu-t4`（Serverless T4）兩個設定檔 |
| | Job `job-aimusic-gen` | | GPU 歌曲生成器（逾時 60 分鐘）|
| | Job `job-aimusic-fetch` | | 下載輔助（CPU）|
| `images.tf` | 映像建置 | `aimusic-v15:<雜湊>`、`aimusic-fetch:<雜湊>` | 在 ACR 雲端建置（`az acr build`，不需本機 docker）；**標籤是原始碼的內容雜湊** |

**平台自動產生、不在 Terraform 裡的東西**（不需處理，`terraform destroy` 會一併移除或由平台移除）：
- `ME_cae-aimusic_…`：Container Apps 環境的受管資源群組，內含內部負載平衡器 `capp-svc-lb`；
- 訂閱的 **Defender for Storage** 自動在資源群組內建立一個 **Event Grid 系統主題**（`<storage>-<GUID>`，事件訂閱 `StorageAntimalwareSubscription`）：每次上傳檔案就通知 Defender 掃描惡意程式。這是訂閱的安全基準，不是本專案的設定，也會產生費用（見[費用估算](#費用估算)）。

### 名稱與設定

- ACR 與 Storage 的名稱是**公開 DNS**（`*.azurecr.io`、`*.blob.core.windows.net`），Azure 要求**全球唯一**，所以帶一個後綴。Terraform 以 `md5(訂閱 ID/資源群組名稱)` 的前 6 碼產生，**同一個訂閱與資源群組永遠得到同樣的名稱**，不需要手動設定，也沒有額外的狀態檔。
- 其他資源只需在資源群組內唯一，名稱由 `name_prefix`（預設 `aimusic`）決定。
- `song`／`lyrics`／`fetch` 不需要知道這些名稱：`infra/config.sh`／`config.ps1` 會在資源群組裡依前綴探索 ACR 與 Storage。要指向其他資源群組：`RG=<名稱>`（bash）或 `$env:RG = '<名稱>'`（PowerShell）。
- 可調的 Terraform 變數見 `infra/terraform/variables.tf`（區域、資源群組名稱、前綴、GPU 規格、逾時…），用 `terraform -chdir=infra/terraform apply -var=location=westus3` 或建立 `infra/terraform/terraform.tfvars`（已被 `.gitignore` 排除）。

## 管理資源：更新與一鍵清除

**日常管理（Terraform）**
```bash
terraform -chdir=infra/terraform apply    # 改了設定或程式後再執行：只更新有差異的部分；每次都會先顯示計畫
cd infra/terraform
terraform plan                  # 與雲端比對：有人在入口網站手動改過什麼？
terraform output                # 資源名稱
terraform state list            # Terraform 管理的資源清單
```
- **改程式會自動重建映像**：映像標籤是 `app/generate_v15.py`、`Dockerfile.v15`（或 `fetch.py`、`Dockerfile.fetch`）的內容雜湊。改了檔案，下一次 `terraform apply` 就會重建並讓 Job 改用新映像；沒改就略過（不會重複建置）。
- `song`／`lyrics`／`fetch` **只啟動 Job 並在啟動時覆寫參數，從不修改資源本身**，所以 `terraform plan` 不會被日常使用弄髒。
- 狀態檔在 `infra/terraform/terraform.tfstate`（本機、已被 `.gitignore` 排除）。**不要刪**；多人協作請改用遠端狀態（Azure Storage backend），注意本專案的 Storage 是私有的，要另開一個專用帳戶。

**一鍵清除（`terraform destroy`）**
```
terraform -chdir=infra/terraform destroy        # 列出將被刪除的 20 個資源，輸入 yes 確認（bash 與 PowerShell 指令相同）
```
- 刪除 Terraform 建立的**全部**資源：資源群組、Storage、ACR、Container Apps 環境與它的受管群組 `ME_…`、Log Analytics… 結束時它們都已經不存在。實測約 27 分鐘，其中 Container Apps 環境就占約 24 分鐘。
- Defender 自動建立、不在 Terraform 管理內的 Event Grid 主題，會隨資源群組一起刪除（provider 設了 `prevent_deletion_if_contains_resources = false`）；Log Analytics 會被**永久刪除**（`permanently_delete_on_destroy = true`），同名可以立刻重建。
- ⚠️ **Storage 裡的歌曲也會被刪除**。`song` 已經把每首 MP3 存到你的 `output/`，但請在確認前自己檢查。
- **不會動**：歌詞用的 Azure OpenAI 帳戶、訂閱層級的 Defender 方案、你本機的 `output/`。
- 清除後再執行 `terraform -chdir=infra/terraform apply` 即可完整重建（映像需要重新建置，環境建立約 16 分鐘，整體約 18–20 分鐘）。

**前提：`infra/terraform/terraform.tfstate` 還在**，Terraform 靠它知道要刪什麼。如果它遺失了，改用手動備援（先永久刪除 Log Analytics，否則同名重建會被軟刪除卡住 14 天）：
```
az monitor log-analytics workspace delete -g rg-aimusic -n log-aimusic --force true --yes
az group delete -n rg-aimusic --yes
```
之後若要再用 Terraform 重建，請先刪除殘留的舊 `terraform.tfstate`（它指向已不存在的資源）。

## 費用估算

> 以下是用 **Azure 公開零售價 × 本專案的實測耗時**算出的**估計**，不是帳單，不含稅；你的訂閱若有額度可能抵扣。價格取自 Retail Prices API（瑞典中部、USD）。

**一首歌的變動成本：約 0.09–0.45 美元，180 秒與 240 秒只差約 0.005 美元。** 主要是 GPU Job 執行時間（約 11–12 分鐘，其中約 6 分鐘是節點啟動與拉映像，我**假設**這段也計費）：

| 項目 | 每首 |
|---|---|
| GPU Job（T4 $0.000095／秒；是否另外計 8 vCPU＋56 GiB 的 $0.00036／秒**未驗證**）| 約 $0.06–0.32 |
| Azure OpenAI（`gpt-5.4`：輸入 $2.50、輸出 $15／百萬 token；token 數為估計）| 約 $0.03–0.07 |
| Log Analytics（$2.99／GB；每月前 5 GB 免費；日誌量為估計）| 約 $0–0.06 |
| Defender 惡意程式掃描（$0.15／GB；每首上傳約 40–50 MB）| 約 $0.006–0.008 |
| 下載 Job（CPU）、Blob 儲存 | < $0.01 |

同一次執行用 `-n 3` 多產生版本，每多一首只多約 $0.02–0.1（只多生成時間，不再付 6 分鐘的啟動）。

**固定成本（不論產幾首歌）：約 $40／月**，所以每月產歌很少時，固定成本才是大頭：

| 項目 | 每月 |
|---|---|
| 內部負載平衡器（平台建立）| 約 $18（$0.025／小時）|
| Defender for Storage（每個 Storage 帳戶）| 約 $9.8（$0.0134／小時）|
| Private Endpoint | 約 $7.3 |
| ACR Basic | $5（超過內含 10 GB 的映像另計）|

**不常使用就用完即清**：`terraform -chdir=infra/terraform destroy` 把固定成本降到 0，下次用之前 `terraform apply` 重建。要看實際金額：入口網站 **Cost Management → Cost analysis →（範圍選資源群組）→ Group by Meter**。

## 疑難排解

| 現象 | 原因與處理 |
|---|---|
| `job 'job-aimusic-gen' not found` | 還沒做一次性建置：`terraform -chdir=infra/terraform apply`；若用了別的資源群組，加上 `RG=<名稱>` |
| `not logged in to Azure` | `az login` |
| `terraform: command not found` | `winget install Hashicorp.Terraform`（或見官網安裝）|
| Terraform 用到了錯的訂閱 | 它使用 `az` 目前選定的訂閱：`az account set --subscription <ID>`，或設 `ARM_SUBSCRIPTION_ID` |
| `terraform apply` 卡在映像建置或失敗 | 建置在 ACR 雲端執行，會自動重試 3 次（Docker Hub 逾時很常見）。若仍失敗：`az acr task list-runs -r <acr> -o table`；再執行一次 `terraform apply` 即可從失敗處繼續。若 `python` 指令不對：`terraform -chdir=infra/terraform apply -var=python_command=python3` |
| `terraform destroy` 無法刪除資源群組 | 本專案已在 provider 設定 `prevent_deletion_if_contains_resources = false`（Defender 自動建立的 Event Grid 主題在群組內，不在 Terraform 管理下）。若你改了這個設定才遇到，請還原 |
| 用 `RG=...` 指向別的資源群組 | `RG=<名稱> bash infra/song.sh ...`；PowerShell：`$env:RG = '<名稱>'` |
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
- 資源群組內若有其他命名相符的 ACR／Storage，`song` 的探索會取第一個；需要時設 `ACR`／`SA` 明確指定。
- `--lossless` 的零件已分別驗證（WAV 下載 60 秒、SHA256 正確；分段拼接與格式不符時拒絕），但「長於 90 秒的歌曲 + `--lossless`」整條流程**沒有端到端跑過**。

## 專案結構

```
app/
  Dockerfile.v15      ACE-Step v1.5 映像（Python 3.11、uv sync --frozen、鎖定 commit）
  generate_v15.py     GPU 端：生成歌曲，上傳 WAV/MP3 並印出 SONG_DONE
  Dockerfile.fetch    下載輔助映像（python-slim，只有 azure-identity 與 azure-storage-blob）
  fetch.py            讀 Blob 並以 base64 印到日誌
infra/
  song.sh   song.ps1     想法 → 歌詞 → 歌曲 → MP3（主要入口）
  lyrics.sh lyrics.ps1   只寫歌詞與標籤
  fetch-song.*           以 blob 名稱下載一首歌
  songcli.py             核心實作（標準函式庫），song / lyrics / fetch 都呼叫它
  build_image.py         在 ACR 建置映像（跳過已存在、失敗重試），由 Terraform 呼叫
  config.sh config.ps1   資源名稱探索（RG、ACR、Storage、Job 名稱）
  _common.sh _common.ps1 共用函式
  terraform/
    versions.tf          Terraform 與 provider 版本、provider 設定
    variables.tf         可調參數
    main.tf              網路、Storage、ACR、身分、Log Analytics、環境、兩個 Job
    images.tf            內容雜湊標籤與映像建置
    outputs.tf           輸出（資源名稱）
    .terraform.lock.hcl  provider 版本鎖定（請提交）
```
