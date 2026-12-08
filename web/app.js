"use strict";
// Option values must match the allow-lists in api/function_app.py.
const GENRES = { pop: "流行", rock: "搖滾", folk: "民謠", ballad: "抒情", lofi: "Lo-fi", jazz: "爵士", electronic: "電子",
                 classical: "管弦", hiphop: "嘻哈", country: "鄉村", rnb: "R&B" };
const MOODS = { gentle: "輕柔", uplifting: "振奮", melancholic: "憂傷", energetic: "活力", dreamy: "夢幻", romantic: "浪漫", epic: "壯闊" };
const VOCALS = { female: "女聲", male: "男聲", instrumental: "純音樂" };
// measured: 60 s song = 8.8 min, 240 s song = 11.3 min (GPU node start ~6-7 min + generation)
const expectedSeconds = (d) => 8 * 60 + 2 * d; // sft_lm; estimate, 4-min case not measured
const TEMPLATE = ["[Verse]", "第一行歌詞", "第二行歌詞", "第三行歌詞", "第四行歌詞", "", "[Chorus]", "副歌第一行", "副歌第二行", "副歌第三行", "副歌第四行", "",
                  "[Verse]", "第二段第一行", "第二段第二行", "第二段第三行", "第二段第四行", "", "[Chorus]", "副歌第一行", "副歌第二行", "副歌第三行", "副歌第四行"].join("\n");

const $ = (id) => document.getElementById(id);
const api = (path) => window.APP_CONFIG.API_URL.replace(/\/$/, "") + path;

function chips(container, name, items, type, selected) {
  for (const [value, label] of Object.entries(items)) {
    const l = document.createElement("label");
    const i = Object.assign(document.createElement("input"), { type, name, value, checked: selected.includes(value) });
    const s = Object.assign(document.createElement("span"), { textContent: label });
    l.append(i, s);
    container.append(l);
  }
}
chips($("genres"), "genre", GENRES, "radio", ["pop"]);
chips($("moods"), "mood", MOODS, "checkbox", []);
chips($("vocals"), "vocal", VOCALS, "radio", ["female"]);

$("idea").addEventListener("input", () => { $("count").textContent = $("idea").value.length; });
$("bpm").addEventListener("input", () => { $("bpmText").textContent = $("bpm").value === "40" ? "自動" : $("bpm").value; });
$("moods").addEventListener("change", (e) => {
  if (document.querySelectorAll("#moods input:checked").length > 3) e.target.checked = false;
});
$("code").value = localStorage.getItem("code") || "";

const TAG = /^\s*\[[^\]]{1,60}\]\s*$/;
const mode = () => document.querySelector("#modes input:checked").value;
const sungLines = () => $("ownLyrics").value.split("\n").filter((l) => l.trim() && !TAG.test(l)).length;
function refreshMode() {
  const own = mode() === "own";
  show("ownBox", own);
  $("ideaLabel").textContent = own ? "情緒／主題備註（選填）" : "歌曲想法";
  $("idea").required = !own;
  $("ownLyrics").required = own;
  $("rights").required = own;
  document.querySelector('#vocals input[value="instrumental"]').closest("label").hidden = own;
  if (own && checked("#vocals")[0] === "instrumental") document.querySelector('#vocals input[value="female"]').checked = true;
  refreshLyrics();
}
function refreshLyrics() {
  const n = sungLines(), d = Number($("duration").value), ideal = Math.max(4, Math.round(d / 8));
  $("lyricStats").textContent = `${n} 行`;
  const hint = $("lyricHint");
  hint.classList.remove("warn");
  if (mode() !== "own" || n === 0) { hint.textContent = `建議約 ${ideal} 行（${d / 60} 分鐘）。`; return; }
  if (n < ideal * 0.5) { hint.textContent = `${d / 60} 分鐘的歌建議約 ${ideal} 行，目前偏少，歌曲後段可能只有伴奏。`; hint.classList.add("warn"); }
  else if (n > ideal * 1.6) { hint.textContent = `${d / 60} 分鐘的歌建議約 ${ideal} 行，目前偏多，節奏會很趕。可改選更長的時間。`; hint.classList.add("warn"); }
  else hint.textContent = `行數合適（建議約 ${ideal} 行）。`;
  if (d >= 120 && !/\[\s*outro/i.test($("ownLyrics").value)) {
    hint.textContent += " 建議在結尾加上 [Outro] 段（可只寫一兩句），歌曲才會有完整的收尾。";
    hint.classList.add("warn");
  }
}
function putLyrics(text) {
  if (!$("ownLyrics").value.trim() || confirm("要用它取代目前的內容嗎？")) { $("ownLyrics").value = text; refreshLyrics(); }
}
$("example").addEventListener("click", () => {
  putLyrics(window.LYRICS_EXAMPLE);
  $("duration").value = "240";                               // the example is a 4-minute song
  document.querySelector('#genres input[value="ballad"]').checked = true;
  refreshLyrics();
});
$("modes").addEventListener("change", refreshMode);
$("ownLyrics").addEventListener("input", refreshLyrics);
$("duration").addEventListener("change", refreshLyrics);
$("template").addEventListener("click", () => putLyrics(TEMPLATE));

const checked = (sel) => [...document.querySelectorAll(sel + " input:checked")].map((x) => x.value);
const show = (id, on) => { $(id).hidden = !on; };
function fail(msg) { $("error").textContent = msg; show("error", !!msg); }

let timer = null;

$("form").addEventListener("submit", async (e) => {
  e.preventDefault();
  fail("");
  $("go").disabled = true;
  localStorage.setItem("code", $("code").value.trim());
  const body = {
    code: $("code").value.trim(), idea: $("idea").value.trim(), genre: checked("#genres")[0], moods: checked("#moods"),
    vocal: checked("#vocals")[0], language: $("language").value, duration: Number($("duration").value),
    ...(mode() === "own" ? { lyrics: $("ownLyrics").value, auto_tags: $("autoTags").checked, rights: $("rights").checked } : {}),
    bpm: $("bpm").value === "40" ? null : Number($("bpm").value),
  };
  try {
    const r = await fetch(api("/api/songs"), { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
    const data = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(data.error || `發生錯誤（${r.status}）`);
    localStorage.setItem("song", JSON.stringify({ id: data.id, duration: body.duration, remaining: data.remaining }));
    location.hash = data.id;
    track(data.id, body.duration, data.remaining);
  } catch (err) {
    fail(err.message === "Failed to fetch" ? "無法連線到伺服器，請稍後再試。" : err.message);
    $("go").disabled = false;
  }
});

function track(id, duration, remaining) {
  show("form", false); show("result", false); show("progress", true);
  $("points").textContent = remaining === undefined ? "" : `今天還剩 ${remaining} 點。`;
  clearInterval(timer);
  const tick = async () => {
    try {
      const r = await fetch(api(`/api/songs/${id}`));
      const s = await r.json();
      if (!r.ok) { clearInterval(timer); return finish(null, s.error || "找不到這首歌"); }
      $("songTitle").textContent = s.title ? `《${s.title}》製作中` : "製作中";
      const total = expectedSeconds(duration || 60);
      $("barFill").style.width = Math.min(95, (s.elapsed / total) * 100) + "%";
      const m = Math.floor(s.elapsed / 60);
      $("stage").textContent = s.state === "queued" ? `已送出，正在啟動 GPU…（已 ${m} 分鐘）`
        : `AI 正在作曲與演唱…（已 ${m} 分鐘，預計約 ${Math.round(total / 60)} 分鐘）`;
      if (s.state === "done") { clearInterval(timer); finish(s); }
      if (s.state === "failed") { clearInterval(timer); finish(null, s.error || "產生失敗，請重試。"); }
    } catch (_) { /* transient network error: keep polling */ }
  };
  tick();
  timer = setInterval(tick, 15000);
}

function finish(s, error) {
  show("progress", false);
  if (!s) { localStorage.removeItem("song"); show("form", true); $("go").disabled = false; fail(error); return; }
  localStorage.removeItem("song");
  $("resultTitle").textContent = `《${s.title}》`;
  const src = api(`/api/songs/${s.id}/audio`);
  $("player").src = src;
  $("download").href = src;
  $("download").setAttribute("download", `${s.title || "song"}.mp3`);
  $("lyrics").textContent = s.lyrics;
  $("caption").textContent = s.caption;
  show("result", true);
}

$("again").addEventListener("click", () => { location.hash = ""; show("result", false); show("form", true); $("go").disabled = false; });

// resume after reload: #<id> in the URL or the last song in localStorage
const hashId = location.hash.slice(1);
const saved = JSON.parse(localStorage.getItem("song") || "null");
if (/^[0-9a-f]{32}$/.test(hashId)) track(hashId, saved && saved.id === hashId ? saved.duration : 60, saved && saved.id === hashId ? saved.remaining : undefined);
else if (saved) { location.hash = saved.id; track(saved.id, saved.duration, saved.remaining); }
refreshMode();

// coming back from the guide page with "use this example"
if (sessionStorage.getItem("useExample")) {
  sessionStorage.removeItem("useExample");
  document.querySelector('#modes input[value="own"]').checked = true;
  refreshMode();
  $("ownLyrics").value = window.LYRICS_EXAMPLE;
  $("duration").value = "240";
  document.querySelector('#genres input[value="ballad"]').checked = true;
  refreshLyrics();
}
