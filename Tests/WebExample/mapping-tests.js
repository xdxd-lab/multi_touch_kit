// Examples/web/index.html 座標換算的測試（scripts/test-web-example.sh 以 macOS 內建的 jsc 執行）。
// MAPPING 由執行腳本從 index.html 的「座標換算」區段取出後放在這個檔案之前。
let failures = 0;
function expect(name, actual, expected, tolerance = 1e-6) {
  const ok = Math.abs(actual - expected) <= tolerance;
  if (!ok) failures++;
  print(`${ok ? "OK" : "NG"}  ${name}: ${actual} (預期 ${expected})`);
}

// MF156LR 在主螢幕右側：全域座標 [1920, 0, 1920, 1080]
const panel = [1920, 0, 1920, 1080];

// 1. Safari 全螢幕（綠色按鈕）且工具列仍顯示：內容區比螢幕矮 52 點、與螢幕底部對齊
{
  const win = { fullscreen: false, screenX: 1920, screenY: 0, outerWidth: 1920, outerHeight: 1080, innerWidth: 1920, innerHeight: 1028 };
  const bottom = mapTouch({ x: 0.5, y: 1 }, win, panel);
  const middle = mapTouch({ x: 0.1, y: 0.5 }, win, panel);
  expect("Safari 工具列：底部 y", bottom.y, 1028);
  expect("Safari 工具列：中間 y（螢幕 540 − 工具列 52）", middle.y, 488);
  expect("Safari 工具列：左側 x 不偏移", middle.x, 192);
  // 舊版的算法（y × innerHeight）：螢幕上顯示的位置 = 內容區頂端 + y × innerHeight，手指在 y × 1080。
  // 誤差 = 52 × (1 − y)：底部 0、中間 26、頂部 52 點，正是回報的「底部最準、越往上越偏下」
  const oldError = (y) => viewportOnScreen(win).top + y * win.innerHeight - y * 1080;
  expect("舊算法誤差：底部", oldError(1), 0);
  expect("舊算法誤差：中間", oldError(0.5), 26);
  expect("舊算法誤差：頂部", oldError(0), 52);
}

// 2. 一般視窗：在觸控螢幕上的 (2100, 100)，標題列＋工具列 80 點
{
  const win = { fullscreen: false, screenX: 2100, screenY: 100, outerWidth: 1000, outerHeight: 800, innerWidth: 1000, innerHeight: 720 };
  const p = mapTouch({ x: 0.25, y: 0.5 }, win, panel);
  expect("視窗模式 x（1920+480−2100）", p.x, 300);
  expect("視窗模式 y（540−100−80）", p.y, 360);
}

// 3. 換算後加上內容區位置，必須等於手指的全域位置（隨機幾何）
{
  let seed = 7;
  const rand = () => (seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648;
  let worst = 0;
  for (let i = 0; i < 1000; i++) {
    const outerWidth = 400 + rand() * 1600, outerHeight = 300 + rand() * 900, toolbar = rand() * 120;
    const win = { fullscreen: false, screenX: rand() * 4000 - 500, screenY: rand() * 1500, outerWidth, outerHeight,
                  innerWidth: outerWidth, innerHeight: outerHeight - toolbar };
    const bounds = [rand() * 4000 - 1000, rand() * 2000 - 500, 800 + rand() * 2000, 600 + rand() * 1500];
    const t = { x: rand(), y: rand() };
    const p = mapTouch(t, win, bounds), v = viewportOnScreen(win);
    worst = Math.max(worst, Math.abs(v.left + p.x - (bounds[0] + t.x * bounds[2])), Math.abs(v.top + p.y - (bounds[1] + t.y * bounds[3])));
  }
  expect("隨機幾何：最大誤差（點）", worst, 0);
}

// 4. Fullscreen API 全螢幕、沒有顯示器資訊：內容區即面板
{
  const win = { fullscreen: true, screenX: 1920, screenY: 0, outerWidth: 1920, outerHeight: 1080, innerWidth: 1920, innerHeight: 1080 };
  const p = mapTouch({ x: 0.3, y: 0.7 }, win, panel);
  expect("全螢幕 x", p.x, 576);
  expect("全螢幕 y", p.y, 756);
  expect("全螢幕模式名稱", p.mode === "fullscreen" ? 1 : 0, 1);
  const q = mapTouch({ x: 0.5, y: 0.5 }, { ...win, fullscreen: false }, null);
  expect("沒有 bounds：x × innerWidth", q.x, 960);
}

// 5. 警告
{
  const screen = { width: 1920, height: 1080 };
  const full = { fullscreen: true, screenX: 0, screenY: 0, outerWidth: 1920, outerHeight: 1080, innerWidth: 1920, innerHeight: 1080, screen };
  expect("全螢幕在不同大小的螢幕上 → 警告", geometryWarning({ ...full, screen: { width: 2560, height: 1440 } }, panel) ? 1 : 0, 1);
  expect("全螢幕在觸控螢幕上 → 無警告", geometryWarning(full, panel) ? 1 : 0, 0);
  const zoomed = { fullscreen: false, screenX: 0, screenY: 0, outerWidth: 1920, outerHeight: 1080, innerWidth: 1745, innerHeight: 900, screen };
  expect("頁面縮放 → 警告", geometryWarning(zoomed, panel) ? 1 : 0, 1);
  expect("沒有 bounds → 警告", geometryWarning(full, null) ? 1 : 0, 1);
}

// 6. 多台螢幕、觸控螢幕的 y 不是 0（議題 #26）。排列與視窗數值取自 Safari 27.2 實機紀錄：
//    主螢幕在右上，觸控螢幕與超長螢幕的 X 起點和寬度相同
const main = [0, 0, 1920, 1080], touch = [-1920, 1607, 1920, 1080], tall = [-1920, -553, 1920, 2160];
/** 視窗放在 display 上、外框左上距離該螢幕左上 (dx, dy)。globalY：瀏覽器回報的 Y 是否為全域座標；選單列 30 點 */
function windowOn(display, dx, dy, { globalY = false, size = [1629, 957], toolbar = 52, dockLeft = 0, dockBottom = 0 } = {}) {
  const [x, y, width, height] = display, top = globalY ? y : 0;
  return {
    fullscreen: false, screenX: x + dx, screenY: top + dy, outerWidth: size[0], outerHeight: size[1], innerWidth: size[0], innerHeight: size[1] - toolbar,
    screen: { width, height, availLeft: x + dockLeft, availTop: top + 30, availWidth: width - dockLeft, availHeight: height - 30 - dockBottom },
  };
}
const inside = (p, win) => p.x >= 0 && p.y >= 0 && p.x < win.innerWidth && p.y < win.innerHeight;
/** 把整片面板掃過一遍，回傳落在網頁內的觸點數 */
function hits(win, bounds) {
  let count = 0;
  for (let i = 0; i <= 40; i++) for (let j = 0; j <= 40; j++) if (inside(mapTouch({ x: i / 40, y: j / 40 }, win, bounds), win)) count++;
  return count;
}
/** 與「視窗的真正全域位置」算出的答案相比的最大誤差 */
function worstError(win, display, dx, dy, bounds, toolbar = 52) {
  let worst = 0;
  for (const [x, y] of [[0, 0], [0.3, 0.6], [1, 1]]) {
    const p = mapTouch({ x, y }, win, bounds);
    worst = Math.max(worst, Math.abs(p.x - (bounds[0] + x * bounds[2] - display[0] - dx)),
                     Math.abs(p.y - (bounds[1] + y * bounds[3] - display[1] - dy - toolbar)));
  }
  return worst;
}

// 6a. 實機點擊：觸點換算的位置要等於 Safari 回報的 clientX／clientY（殘差約 1 點）。
//     位置 2 另有一筆手指移動過的點擊，起點與放開處不同，不列入
{
  const taps = {
    "位置 1": [windowOn(touch, 120, 55), [[0.48437, 0.6079, 809, 549], [0.59943, 0.53573, 1030, 471], [0.49935, 0.53093, 838, 466], [0.1863, 0.27881, 237, 194],
      [0.79266, 0.27759, 1401, 192], [0.18226, 0.8014, 229, 758], [0.78766, 0.824, 1392, 782]]],
    "位置 2": [windowOn(touch, 257, 84), [[0.55019, 0.52017, 799, 425], [0.25641, 0.30976, 235, 198]]],
  };
  for (const [name, [win, pairs]] of Object.entries(taps)) {
    let worst = 0;
    for (const [x, y, clientX, clientY] of pairs) {
      const p = mapTouch({ x, y }, win, touch);
      worst = Math.max(worst, Math.abs(p.x - clientX), Math.abs(p.y - clientY));
    }
    expect(`實機點擊 ${name}（${pairs.length} 點）：最大誤差`, worst, 0, 2);
    expect(`實機點擊 ${name}：無警告`, geometryWarning(win, touch) === "" ? 1 : 0, 1);
  }
}

// 6b. 視窗在別台螢幕：觸點一律不在網頁內。Y 分螢幕計算時還要警告
{
  // 實機 hello 紀錄：視窗在超長螢幕上，screenY 1103、工具列 90 點。舊算法會把面板上緣的觸點算進網頁
  const recorded = windowOn(tall, 70, 1103, { toolbar: 90 });
  const old = 1607 + 0.3 * 1080 - viewportOnScreen(recorded).top;
  expect("超長螢幕（實機紀錄）：舊算法誤判為網頁內", old >= 0 && old < recorded.innerHeight ? 1 : 0, 1);
  for (const globalY of [false, true]) {
    const kind = globalY ? "Y 全域" : "Y 分螢幕";
    const elsewhere = { "超長螢幕上緣": [tall, 120, 55], "超長螢幕中間": [tall, 120, 600], "超長螢幕（實機紀錄）": [tall, 70, 1103], "主螢幕": [main, 120, 55] };
    for (const [name, [display, dx, dy]] of Object.entries(elsewhere)) {
      const win = windowOn(display, dx, dy, { globalY });
      expect(`${kind}、${name}：落在網頁內的觸點`, hits(win, touch), 0);
      if (!globalY) {
        expect(`${kind}、${name}：警告視窗不在觸控螢幕上`, geometryWarning(win, touch).includes("不在觸控螢幕上") ? 1 : 0, 1);
        const p = mapTouch({ x: 0.5, y: 0.5 }, win, touch);
        expect(`${kind}、${name}：座標是有限的負數`, Number.isFinite(p.x) && Number.isFinite(p.y) && p.x < 0 && p.y < 0 ? 1 : 0, 1);
      }
    }
    for (const [dx, dy] of [[120, 55], [257, 84]]) {
      expect(`${kind}、觸控螢幕 (${dx}, ${dy})：最大誤差`, worstError(windowOn(touch, dx, dy, { globalY }), touch, dx, dy, touch), 0);
    }
  }
}

// 6c. 其他排列：面板的 y 為負、面板移到別處、Dock 在左側或下方。面板在主螢幕正下方且大小相同時，由 globalY 分辨
{
  for (const globalY of [false, true]) {
    const kind = globalY ? "Y 全域" : "Y 分螢幕";
    for (const bounds of [[1920, -700, 1920, 1080], [-1920, 1607, 1920, 1080], [0, 1080, 1920, 1080], [0, -1080, 1920, 1080], [1920, 0, 1920, 1080]]) {
      for (const dock of [{}, { dockLeft: 70 }, { dockBottom: 80 }]) {
        const win = windowOn(bounds, 200, 100, { globalY, ...dock });
        expect(`${kind}、面板 (${bounds[0]}, ${bounds[1]}) ${JSON.stringify(dock)}：最大誤差`, worstError(win, bounds, 200, 100, bounds), 0);
      }
    }
  }
  const below = [0, 1080, 1920, 1080];
  const known = { ...windowOn(main, 100, 60), globalY: true };
  expect("已知 Y 為全域：視窗在正上方同大小的主螢幕 → 觸點不在網頁內", hits(known, below), 0);
  // 無法分辨的情況：分螢幕計算的 Y 看不出是上面還是下面那台，會當成在觸控螢幕上（docs/server-protocol.md 有說明）
  expect("限制：上下排列且大小相同的螢幕，Y 分螢幕時當成在觸控螢幕上", screenOrigin(windowOn(main, 100, 60), below) === "panel" ? 1 : 0, 1);
}

// 6d. 全螢幕：Safari 綠色按鈕（工具列 52 點）與 Fullscreen API
{
  const green = windowOn(touch, 0, 0, { size: [1920, 1080] });
  expect("Safari 綠色按鈕全螢幕：最大誤差", worstError(green, touch, 0, 0, touch), 0);
  const api = { ...windowOn(touch, 0, 0, { size: [1920, 1080], toolbar: 0 }), fullscreen: true };
  const p = mapTouch({ x: 0.3, y: 0.7 }, api, touch);
  expect("Fullscreen API：x", p.x, 576);
  expect("Fullscreen API：y", p.y, 756);
  expect("Fullscreen API 在觸控螢幕上：無警告", geometryWarning(api, touch) === "" ? 1 : 0, 1);
  for (const [name, display] of [["同大小的主螢幕", main], ["超長螢幕", tall]]) {
    const win = { ...windowOn(display, 0, 0, { size: display.slice(2), toolbar: 0 }), fullscreen: true };
    expect(`Fullscreen API 在${name}上：警告`, geometryWarning(win, touch) ? 1 : 0, 1);
  }
}

print(failures === 0 ? "ALL PASS" : `${failures} FAIL`);
if (failures) throw new Error(`${failures} 項失敗`);
