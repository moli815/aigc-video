const $ = id => document.getElementById(id);
const API = "https://xmy-test-d5g8c0xcifcefcfd5-1449098021.ap-shanghai.app.tcloudbase.com";
const sessionKey = "bossai-member-session";
const MAX_IMAGES = 6;
const MAX_IMAGE_DATA = 350000;
const samples = ["梳理本周运营重点", "制作一张产品宣传海报", "上传图片后描述你想改哪里"];
const allowedRoles = new Set(["user", "assistant"]);
const tools = ["image_generate", "image_edit"].map(name => ({
  type: "function",
  function: {
    name,
    description: name === "image_generate"
      ? "用户明确要求生成新图、设计海报或整体重绘时调用。只分析上传图片时直接用文字回答。"
      : "用户要求修改图片、换色、增删或修改局部时调用。必须绑定实际底图，不可用文生图替代。",
    parameters: {
      type: "object",
      properties: {
        prompt: { type: "string", description: "制作要求。明确编辑时保留用户位置、范围和保留项。实际印刷的文字另放 structured.text。" },
        source: { type: "string", enum: ["none", "attached", "last", "both"], description: "none 无原图，attached 本轮上传，last 上轮成图，both 上轮底图加本轮附件。不可凭空选择照片。" },
        source_index: { type: "integer", minimum: 1, maximum: MAX_IMAGES },
        source_indexes: { type: "array", items: { type: "integer", minimum: 1, maximum: MAX_IMAGES }, minItems: 1, maxItems: MAX_IMAGES, description: "按选择顺序列出原附件序号，底图在首，序号从1开始。" },
        reference_roles: { type: "array", items: { type: "string" }, maxItems: MAX_IMAGES, description: "与实际输入一一对应。" },
        aspect_ratio: { type: "string", description: "生图应按用途选择画幅，已有图只在用户明确要求时改变比例。" },
        render_intent: { type: "string", enum: ["flat_artwork", "mockup"] },
        structured: {
          type: "object",
          properties: {
            text: { type: "array", items: { type: "object", properties: {
              key: { type: "string" }, role: { type: "string", enum: ["title", "subtitle", "body", "label", "contact", "footer"] }, text: { type: "string" },
            }, required: ["key", "role", "text"] } },
          },
        },
      },
      required: name === "image_edit" ? ["prompt", "source"] : ["prompt"],
    },
  },
}));

let token = sessionStorage.getItem(sessionKey) || "";
let owner = "";
let member;
let chats = [];
let selected = null;
let attachments = [];
let busy = false;
let preparing = false;
let cloudLoading = false;
let cloudHistory = [];
let cloudLoaded = false;
let persistWarning = "";
let authEpoch = 0;
const database = new Promise((resolve, reject) => {
  const req = indexedDB.open("bossai-member", 1);
  req.onupgradeneeded = () => req.result.createObjectStore("chats", { keyPath: "owner" });
  req.onsuccess = () => resolve(req.result);
  req.onerror = () => reject(req.error);
});
database.catch(() => {});

async function localRecord(key, data) {
  const db = await database;
  return new Promise((resolve, reject) => {
    const tx = db.transaction("chats", data ? "readwrite" : "readonly");
    const store = tx.objectStore("chats");
    const req = data ? store.put({ owner: key, chats: data }) : store.get(key);
    tx.oncomplete = () => resolve(req.result);
    tx.onabort = tx.onerror = () => reject(tx.error || req.error);
  });
}

function active() { return chats.find(chat => chat.id === selected); }
function element(name, className, text) {
  const item = document.createElement(name);
  if (className) item.className = className;
  if (text) item.textContent = text;
  return item;
}
function notice(id, text = "") {
  const item = $(id);
  item.hidden = !text;
  item.textContent = text;
}
function status(text = "") { notice("turn-status", [text, persistWarning].filter(Boolean).join(" ")); }
function save() {
  return localRecord(owner, chats).catch(() => {
    persistWarning = "浏览器未能保存本次历史，请先下载需要保留的图片。";
    status();
  });
}
function safeURL(value) {
  try {
    const url = new URL(value);
    return url.protocol === "https:" && !url.username && !url.password ? url.href : "";
  } catch { return ""; }
}
function imageData(value) { return typeof value === "string" && /^data:image\/(?:jpeg|png|webp);base64,/.test(value); }
function sourceURL(value) { return imageData(value) ? value : safeURL(value); }
function accountOf(memberToken) {
  try {
    const [payload, signature, ...extra] = memberToken.split(".");
    if (payload && signature && !extra.length) {
      const decoded = atob(payload.replace(/-/g, "+").replace(/_/g, "/"));
      const claims = JSON.parse(new TextDecoder().decode(Uint8Array.from(decoded, char => char.charCodeAt(0))));
      if (typeof claims.sub === "string" && claims.sub && claims.t === "member") return claims.sub;
    }
  } catch {
    // The server verifies the session before browser history is loaded.
  }
  throw new Error("会员会话无效，请重新登录。");
}

function clearSession() {
  authEpoch++;
  token = owner = "";
  member = undefined;
  sessionStorage.removeItem(sessionKey);
  chats = cloudHistory = attachments = [];
  selected = null;
  cloudLoaded = false;
  cloudLoading = false;
  persistWarning = "";
  $("feed").replaceChildren();
  $("history").replaceChildren();
  $("prompt").value = "";
  $("workspace").hidden = true;
  $("login").hidden = false;
  menu(false);
}

class ApiError extends Error {
  constructor(code, message, statusCode) {
    super(message);
    this.code = code;
    this.statusCode = statusCode;
  }
}
async function api(route, { body, stream = false, signal } = {}) {
  const currentToken = token;
  const headers = {};
  if (body) headers["Content-Type"] = "application/json";
  if (currentToken && route !== "/api/login") headers.Authorization = "Bearer " + currentToken;
  const response = await fetch(API + route, {
    method: body ? "POST" : "GET", headers, body: body ? JSON.stringify(body) : undefined,
    signal, cache: "no-store", credentials: "omit", redirect: "error",
  });
  if (response.ok && stream && response.headers.get("content-type")?.includes("text/event-stream")) return response;
  const data = await response.json().catch(() => null);
  if (!response.ok || !data || data.ok === false || data.error) {
    const source = typeof data?.error === "object" ? data.error : data;
    const message = source?.message || source?.msg || (response.status === 429 ? "请求过多或额度不足，请稍后重试。" : "服务暂未返回有效结果，请稍后重试。");
    if (response.status === 401 && route !== "/api/login" && token === currentToken) {
      clearSession();
      notice("login-status", message);
    }
    throw new ApiError(source?.code || data?.error, message, response.status);
  }
  return data;
}

function updateMember(data) {
  member = data;
  $("display-name").textContent = data.displayName || "会员";
  const date = data.memberUntil ? new Date(data.memberUntil) : null;
  $("member-info").textContent = date && Number.isFinite(date.getTime()) ? "有效期至 " + new Intl.DateTimeFormat("zh-CN").format(date) : "";
  const remaining = data.usage?.pool?.pctRemaining;
  $("balance").textContent = typeof remaining === "number" ? "额度余 " + Math.min(100, Math.max(0, remaining)) + "%" : "";
}

async function enter(candidate) {
  const key = accountOf(candidate);
  token = candidate;
  const generation = ++authEpoch;
  const data = await api("/api/me");
  const stored = await localRecord(key).catch(() => null);
  if (generation !== authEpoch) return;
  owner = key;
  sessionStorage.setItem(sessionKey, token);
  chats = Array.isArray(stored?.chats) ? stored.chats : [];
  selected = chats[0]?.id || null;
  updateMember(data);
  $("login").hidden = true;
  $("workspace").hidden = false;
  $("password").value = "";
  draw();
}

$("login-form").addEventListener("submit", async event => {
  event.preventDefault();
  $("login-submit").disabled = true;
  notice("login-status", "正在登录…");
  try {
    const data = await api("/api/login", { body: { username: $("username").value.trim(), password: $("password").value } });
    await enter(data.token);
    notice("login-status");
  } catch (error) {
    clearSession();
    notice("login-status", error.message);
  } finally { $("login-submit").disabled = false; }
});

function menu(open) {
  $("workspace").classList.toggle("menu-open", open);
  $("dismiss-menu").hidden = !open;
  $("toggle-menu").setAttribute("aria-expanded", String(open));
}
$("toggle-menu").onclick = () => menu(!$("workspace").classList.contains("menu-open"));
$("dismiss-menu").onclick = () => menu(false);
document.addEventListener("keydown", event => { if (event.key === "Escape") menu(false); });
$("sign-out").onclick = () => { clearSession(); notice("login-status"); };
$("new-chat").onclick = () => choose(null);
function choose(id) {
  if (busy || preparing) return;
  selected = id;
  attachments = [];
  $("prompt").value = "";
  status();
  menu(false);
  draw();
}

async function loadCloud() {
  if (cloudLoading || busy) return;
  const stamp = authEpoch;
  cloudLoading = true;
  drawHistory();
  try {
    const conversations = new Map();
    const messages = new Map();
    let after = 0;
    let watermark = null;
    let more;
    let pages = 0;
    do {
      const params = new URLSearchParams({ since: "0", after: String(after), limit: "100" });
      if (watermark !== null) params.set("watermark", String(watermark));
      const response = await api("/api/sync/v2/pull?" + params);
      if (stamp !== authEpoch) return;
      for (const row of response.items || []) {
        if (row.kind !== "conversation" && row.kind !== "message") continue;
        let payload;
        try { payload = typeof row.payload === "string" ? JSON.parse(row.payload) : row.payload; }
        catch { continue; }
        if (!payload?.id) continue;
        const map = row.kind === "conversation" ? conversations : messages;
        if (row.deleted || payload.isDeleted) map.delete(payload.id);
        else map.set(payload.id, payload);
      }
      after = response.after;
      watermark = response.watermark;
      more = response.hasMore;
    } while (more && ++pages < 15);
    const byParent = new Map();
    for (const message of messages.values()) {
      if (!allowedRoles.has(message.role)) continue;
      const parent = message.conversationId;
      if (!byParent.has(parent)) byParent.set(parent, []);
      byParent.get(parent).push(message);
    }
    cloudHistory = [...conversations.values()].sort((a, b) => b.updatedAt - a.updatedAt)
      .map(c => ({ id: c.id, title: c.title || "未命名对话", messages: (byParent.get(c.id) || []).sort((a, b) => a.createdAt - b.createdAt) }));
    cloudLoaded = true;
    if (more) status("已载入部分原 App 历史。");
  } catch (error) { if (stamp === authEpoch) status(error.message); }
  finally {
    if (stamp === authEpoch) { cloudLoading = false; drawHistory(); }
  }
}

function openCloud(entry) {
  if (busy || preparing) return;
  const existing = chats.find(chat => chat.cloudId === entry.id);
  if (existing) { choose(existing.id); return; }
  const chat = {
    id: crypto.randomUUID(), title: entry.title, cloudId: entry.id,
    messages: entry.messages.map(message => ({ role: message.role, text: String(message.text || "") })),
  };
  chats.unshift(chat);
  choose(chat.id);
  void save();
}

function drawHistory() {
  const history = $("history");
  history.replaceChildren();
  for (const chat of chats) {
    const button = element("button", "", chat.title);
    button.type = "button";
    button.setAttribute("aria-current", String(chat.id === selected));
    button.onclick = () => choose(chat.id);
    history.append(button);
  }
  if (cloudLoaded) {
    history.append(element("div", "history-title", cloudHistory.length ? "原 App 云历史 · 文本" : "暂无原 App 云历史"));
    for (const entry of cloudHistory) {
      const button = element("button", "", entry.title);
      button.onclick = () => openCloud(entry);
      history.append(button);
    }
  }
  const cloudButton = element("button", "cloud-button", cloudLoading ? "正在读取…" : cloudLoaded ? "刷新原 App 云历史" : "读取原 App 云历史");
  cloudButton.disabled = cloudLoading || busy;
  cloudButton.onclick = loadCloud;
  history.append(cloudButton);
}

function drawAttachments() {
  const tray = $("attachments");
  tray.replaceChildren();
  attachments.forEach((file, index) => {
    const box = element("div", "preview");
    const img = element("img");
    img.src = file.data;
    img.alt = file.name;
    const remove = element("button", "", "×");
    remove.type = "button";
    remove.setAttribute("aria-label", "移除 " + file.name);
    remove.onclick = () => { attachments.splice(index, 1); drawAttachments(); controls(); };
    box.append(img, remove);
    tray.append(box);
  });
}
function imageRow(msg, latestImage) {
  const row = element("article", "message " + msg.role);
  if (msg.role === "assistant") row.append(element("div", "speaker", "中防 AI"));
  const copy = element("p", "copy", msg.text || "");
  row.append(copy);
  for (const file of msg.attachments || []) {
    if (!imageData(file.data)) continue;
    const img = element("img");
    img.src = file.data;
    img.alt = file.name;
    row.append(img);
  }
  const src = sourceURL(msg.image?.data || msg.image?.url);
  if (src) {
    const picture = element("img");
    picture.src = src;
    picture.alt = "生成结果";
    picture.onerror = () => { picture.alt = "图片地址已失效，已保存的网页对话仍可查看。"; };
    const actions = element("div", "asset-actions");
    const link = element("a", "", imageData(src) ? "下载原图" : "打开原图");
    link.href = src;
    if (imageData(src)) link.download = "中防AI-" + msg.image.requestId + (src.startsWith("data:image/jpeg") ? ".jpg" : ".png");
    else { link.target = "_blank"; link.rel = "noopener noreferrer"; }
    actions.append(link);
    if (msg.image === latestImage) {
      const edit = element("button", "", "继续编辑");
      edit.type = "button";
      edit.onclick = () => {
        if (busy) return;
        $("prompt").value = "请编辑刚才生成的图片：";
        $("prompt").focus();
        controls();
      };
      actions.append(edit);
    }
    row.append(picture, actions);
  }
  return { row, copy };
}
function draw(scroll = true) {
  const chat = active();
  $("chat-title").textContent = chat?.title || "新对话";
  $("pending-image").hidden = !chat?.pending;
  const feed = $("feed");
  feed.replaceChildren();
  if (!chat?.messages.length) {
    const welcome = element("div", "welcome");
    welcome.append(element("h1", "", "今天想做点什么？"), element("p", "", "可以直接提问，也可以上传图片，让中防 AI 分析、生成或修改。"));
    const ideas = element("div", "ideas");
    for (const prompt of samples) {
      const button = element("button", "", prompt);
      button.type = "button";
      button.onclick = () => {
        if (prompt === samples[2]) $("files").click();
        else { $("prompt").value = prompt; $("prompt").focus(); controls(); }
      };
      ideas.append(button);
    }
    welcome.append(ideas);
    feed.append(welcome);
  } else {
    const latestImage = chat.messages.findLast(message => message.image)?.image;
    for (const msg of chat.messages) feed.append(imageRow(msg, latestImage).row);
  }
  drawHistory();
  drawAttachments();
  controls();
  if (scroll) feed.scrollTop = feed.scrollHeight;
}

function controls() {
  $("send").disabled = busy || preparing || Boolean(active()?.pending) || (!$("prompt").value.trim() && !attachments.length);
  $("attach").disabled = busy || preparing || attachments.length >= MAX_IMAGES;
  $("recover-image").disabled = busy;
  $("new-chat").disabled = busy || preparing;
  $("sign-out").disabled = busy;
}
$("prompt").addEventListener("input", controls);
$("prompt").addEventListener("keydown", event => {
  if (event.key === "Enter" && !event.shiftKey && !event.isComposing && matchMedia("(pointer:fine)").matches) {
    event.preventDefault();
    if (!$("send").disabled) $("composer").requestSubmit();
  }
});
$("attach").onclick = () => $("files").click();

function dataOf(blob) {
  return new Promise((resolve, reject) => {
    const read = new FileReader();
    read.onload = () => resolve(read.result);
    read.onerror = () => reject(read.error);
    read.readAsDataURL(blob);
  });
}
async function prepareImage(file) {
  if (file.size > 20 * 1024 * 1024) throw new Error("单张图片请控制在 20 MB 以内。");
  if (["image/png", "image/jpeg", "image/webp"].includes(file.type) && file.size <= 250000) {
    return { name: file.name, data: await dataOf(file) };
  }
  const url = URL.createObjectURL(file);
  try {
    const image = new Image();
    image.src = url;
    await image.decode();
    const ratio = Math.min(1, 1500 / Math.max(image.naturalWidth, image.naturalHeight));
    const canvas = document.createElement("canvas");
    canvas.width = Math.max(1, Math.round(image.naturalWidth * ratio));
    canvas.height = Math.max(1, Math.round(image.naturalHeight * ratio));
    const ctx = canvas.getContext("2d");
    ctx.drawImage(image, 0, 0, canvas.width, canvas.height);
    const pixels = ["image/png", "image/webp"].includes(file.type)
      ? ctx.getImageData(0, 0, canvas.width, canvas.height).data : null;
    let transparent = false;
    for (let i = 3; pixels && i < pixels.length; i += 4) {
      if (pixels[i] < 255) { transparent = true; break; }
    }
    const mime = transparent ? "image/png" : "image/jpeg";
    let data = canvas.toDataURL(mime, .82);
    if (!transparent && data.length > MAX_IMAGE_DATA) data = canvas.toDataURL(mime, .59);
    for (let i = 0; i < 5 && data.length > MAX_IMAGE_DATA; i++) {
      canvas.width = Math.max(1, Math.floor(canvas.width * .75));
      canvas.height = Math.max(1, Math.floor(canvas.height * .75));
      ctx.drawImage(image, 0, 0, canvas.width, canvas.height);
      data = canvas.toDataURL(mime, .7);
    }
    if (data.length > MAX_IMAGE_DATA) throw new Error("这张图片仍太大，请先缩小再上传。");
    return { name: file.name, data };
  } catch (error) {
    if (error instanceof DOMException) throw new Error("浏览器无法读取这张图片，请换成 JPG、PNG 或 WebP。");
    throw error;
  } finally { URL.revokeObjectURL(url); }
}
$("files").onchange = async event => {
  if (busy || preparing) return;
  const stamp = authEpoch;
  const files = [...event.target.files];
  event.target.value = "";
  const room = MAX_IMAGES - attachments.length;
  const errors = files.length > room ? ["每次最多上传 6 张图片。"] : [];
  preparing = true;
  controls();
  try {
    for (const file of files.slice(0, room)) {
      try {
        const prepared = await prepareImage(file);
        if (stamp === authEpoch) attachments.push(prepared);
      } catch (error) { errors.push(error.message); }
    }
  } finally {
    preparing = false;
    if (stamp === authEpoch) { status(errors.join(" ")); drawAttachments(); controls(); }
  }
};

function conversationOf(chat, last) {
  const messages = [];
  let size = 0;
  for (const msg of chat.messages.slice(0, -1).reverse()) {
    if (!msg.text || !allowedRoles.has(msg.role)) continue;
    size += msg.text.length;
    if (size > 42000) break;
    messages.unshift({ role: msg.role, content: msg.text });
  }
  messages.unshift({ role: "system", content: "你是中防 AI 会员助手。按用户意图回答。用户要求实际创作或编辑图片时调用一次最合适的图片工具，工具以外不要声称已完成。不要把风格、操作说明或内部标签当成画面文字。当前图片附件的 source_index 按用户上传顺序从1开始。" });
  const latest = chat.messages.at(-1);
  const text = latest.text || "请看这些图片，并介绍主要内容。";
  const parts = [{ type: "text", text }];
  for (const file of latest.attachments) parts.push({ type: "image_url", image_url: { url: file.data } });
  if (last) messages[0].content += " 本会话已有一张成图，可以在用户要求继续修改时使用 source=last。";
  messages.push({ role: "user", content: parts.length > 1 ? parts : text });
  return messages;
}

async function readChat(response, show) {
  const calls = new Map();
  let text = "";
  function accept(message, incremental) {
    if (typeof message.content === "string") {
      text += message.content;
      show(text);
    }
    for (const [position, call] of (message.tool_calls || []).entries()) {
      const id = call.index ?? position;
      const row = calls.get(id) || { name: "", arguments: "" };
      if (incremental) {
        row.name += call.function?.name || "";
        row.arguments += call.function?.arguments || "";
      } else {
        row.name = call.function?.name || "";
        row.arguments = call.function?.arguments || "";
      }
      calls.set(id, row);
    }
  }
  if (!(response instanceof Response)) {
    accept(response.choices?.[0]?.message || {}, false);
    return { text, call: [...calls.values()].find(call => tools.some(tool => tool.function.name === call.name)) };
  }
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let pending = "";
  let complete = false;
  function line(value) {
    if (!value.startsWith("data:")) return;
    const body = value.slice(5).trim();
    if (body === "[DONE]") { complete = true; return; }
    if (!body) return;
    let event;
    try { event = JSON.parse(body); } catch { return; }
    if (event.error) throw new Error(event.error.message || event.error.msg || "本次回复中断，请重试。");
    const choice = event.choices?.[0];
    if (!choice) return;
    accept(choice.delta || {}, true);
    if (["stop", "tool_calls"].includes(choice.finish_reason)) complete = true;
  }
  try {
    while (true) {
      const chunk = await reader.read();
      if (chunk.done) break;
      pending += decoder.decode(chunk.value, { stream: true });
      const lines = pending.split(/\r?\n/);
      pending = lines.pop();
      lines.forEach(line);
    }
    line(pending + decoder.decode());
  } finally { await reader.cancel().catch(() => {}); }
  if (!complete) throw new Error("本次回复没有接收完整，请重新发送。");
  return { text, call: [...calls.values()].find(call => tools.some(tool => tool.function.name === call.name)) };
}

async function imageBody(call, currentFiles, last) {
  const args = JSON.parse(call.arguments);
  const editing = call.name === "image_edit";
  const source = args.source || (currentFiles.length && editing ? "attached" : "none");
  let images = [];
  if (source === "attached" || source === "both") {
    const slots = Array.isArray(args.source_indexes) && args.source_indexes.length ? args.source_indexes : [args.source_index || 1];
    if (slots.length > MAX_IMAGES || new Set(slots).size !== slots.length ||
        slots.some(slot => !Number.isInteger(slot) || !currentFiles[slot - 1])) throw new Error("无法确定要用哪张附件，请指明附件编号后再发。");
    images = slots.map(slot => currentFiles[slot - 1].data);
  }
  if (source === "last" || source === "both") {
    const src = sourceURL(last?.data || last?.url);
    if (!src) throw new Error("找不到上次成图，请重新上传底图。");
    images.unshift(src);
  }
  if (editing && !images.length) throw new Error("这次编辑缺少底图，请先上传原图。");
  if (images.length > MAX_IMAGES) throw new Error("单次图片任务最多可用 6 张参考图。");
  const structured = args.structured;
  if (structured?.preserve_assets?.length) {
    throw new Error("网页版还未支持原件精确叠加。请使用原 App 完成 Logo 或二维码的原样替换。");
  }
  let aspect = args.aspect_ratio;
  if (editing && !aspect && images[0]) {
    try {
      const preview = new Image();
      preview.src = images[0];
      await preview.decode();
      if (preview.naturalWidth && preview.naturalHeight) aspect = preview.naturalWidth + ":" + preview.naturalHeight;
    } catch { /* The image service still validates the uploaded original. */ }
  }
  return {
    requestId: crypto.randomUUID(), task_kind: editing ? "edit" : images.length ? "reference" : "generate",
    prompt: String(args.prompt || ""), structured, aspect_ratio: aspect, render_intent: args.render_intent,
    image: images.length ? images : undefined, requested_count: 1,
    reference_roles: Array.isArray(args.reference_roles) && args.reference_roles.length === images.length ? args.reference_roles : undefined,
  };
}

async function storeImage(url) {
  try {
    const response = await fetch(url, { credentials: "omit", signal: AbortSignal.timeout(12000) });
    if (!response.ok) return;
    const blob = await response.blob();
    if (blob.size <= 7 * 1024 * 1024 && ["image/png", "image/jpeg", "image/webp"].includes(blob.type)) return await dataOf(blob);
  } catch { /* The signed URL remains usable for the current session. */ }
}

async function finishImage(chat, stamp) {
  const pending = chat.pending;
  status("正在生成图片，可能需要一两分钟…");
  try {
    const data = await api("/img/image", { body: pending.body, signal: AbortSignal.timeout(310000) });
    const url = safeURL(data.url);
    if (!url) throw new ApiError("IN_PROGRESS", "还没有收到完整图片，请查看任务结果。", 409);
    const bytes = await storeImage(url);
    if (stamp !== authEpoch) return;
    chat.messages.push({ role: "assistant", text: data.priceWarning || "", image: { url, data: bytes, requestId: pending.body.requestId } });
    delete chat.pending;
    await save();
    status();
  } catch (error) {
    if (stamp !== authEpoch) return;
    if (error instanceof ApiError && error.statusCode < 500 && error.code !== "IN_PROGRESS") {
      delete chat.pending;
      await save();
    }
    status(error.message);
  }
}

$("recover-image").onclick = async () => {
  const chat = active();
  if (busy || !chat?.pending) return;
  const stamp = authEpoch;
  busy = true;
  controls();
  try { await finishImage(chat, stamp); }
  finally { busy = false; if (stamp === authEpoch) draw(); }
};

$("composer").onsubmit = async event => {
  event.preventDefault();
  const text = $("prompt").value.trim();
  if (busy || preparing || (!text && !attachments.length) || active()?.pending) return;
  const stamp = authEpoch;
  busy = true;
  let chat = active();
  if (!chat) {
    chat = { id: crypto.randomUUID(), title: text.slice(0, 26) || "图片对话", messages: [] };
    chats.unshift(chat);
    selected = chat.id;
  }
  const oldImage = chat.messages.findLast(message => message.image)?.image;
  const sent = { role: "user", text, attachments };
  chat.messages.push(sent);
  $("prompt").value = "";
  attachments = [];
  status();
  draw();
  const waiting = imageRow({ role: "assistant", text: "正在回复…" });
  $("feed").append(waiting.row);
  $("feed").scrollTop = $("feed").scrollHeight;
  try {
    await save();
    const response = await api("/api/chat/completions", { stream: true, signal: AbortSignal.timeout(160000), body: {
      stream: true, chatMode: "standard", requestId: crypto.randomUUID(), messages: conversationOf(chat, oldImage), tools,
    } });
    const result = await readChat(response, partial => {
      if (stamp !== authEpoch) return;
      waiting.copy.textContent = partial;
      $("feed").scrollTop = $("feed").scrollHeight;
    });
    if (stamp !== authEpoch) return;
    if (result.call) {
      const body = await imageBody(result.call, sent.attachments, oldImage);
      if (stamp !== authEpoch) return;
      chat.pending = { body };
      await save();
      await finishImage(chat, stamp);
    } else {
      if (!result.text.trim()) throw new Error("没有收到有效回复，请重新发送。");
      chat.messages.push({ role: "assistant", text: result.text });
      await save();
    }
  } catch (error) { if (stamp === authEpoch) status(error.message); }
  finally {
    busy = false;
    if (stamp === authEpoch) {
      draw();
      void api("/api/me").then(data => { if (stamp === authEpoch) updateMember(data); }).catch(() => {});
    }
  }
};

if (token) {
  notice("login-status", "正在恢复登录…");
  void enter(token).catch(error => { clearSession(); notice("login-status", error.message); });
}

