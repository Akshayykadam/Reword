const host = "app.reword.chrome";
let current;
let latestClick;

async function handlesDefaultShortcut() {
  const commands = await chrome.commands.getAll();
  const shortcut = commands.find((command) => command.name === "reword-selection")?.shortcut ?? "";
  const modifiers = shortcut.toLowerCase().replace(/option|alt|⌥/g, "a").replace(/shift|⇧/g, "s").replace(/[+\s]/g, "");
  return modifiers === "asw" || modifiers === "saw";
}

async function verifyConnection() {
  const handlesShortcut = await handlesDefaultShortcut();
  chrome.runtime.sendNativeMessage(host, { type: "status", handlesShortcut }, () => {
    // Setup may still be pending. The next Reword action will check again.
    void chrome.runtime.lastError;
  });
}

chrome.runtime.onStartup.addListener(verifyConnection);
chrome.runtime.onInstalled.addListener(() => {
  verifyConnection();
  chrome.contextMenus.removeAll(() => {
    chrome.contextMenus.create({
      id: "reword",
      title: "Reword…",
      contexts: ["selection"],
      documentUrlPatterns: ["http://*/*", "https://*/*"],
    });
  });
});

function selectionForMenu(info, capture) {
  if (capture?.sensitive) return;
  const selected = info.selectionText ?? "";

  if (info.editable && capture?.text?.trim()) {
    if (!selected.trim() || selected === capture.text) {
      return { text: capture.text, editable: capture.editable === true };
    }
  }

  if (selected.trim() && (!info.editable || capture)) {
    return { text: selected, editable: false };
  }
}

chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (info.menuItemId === "reword") openSelection(tab, info);
});

chrome.commands.onCommand.addListener((command, tab) => {
  if (command === "reword-selection") openSelection(tab);
});

async function openSelection(tab, info) {
  if (tab?.id === undefined) return;
  const session = crypto.randomUUID();
  latestClick = session;

  let capture;
  let documentTarget;
  if (!info || info.editable) {
    try {
      const target = { tabId: tab.id, frameIds: [info?.frameId ?? 0] };
      const [script] = await chrome.scripting.executeScript({ target, files: ["editor.js"] });
      if (latestClick !== session) return;
      documentTarget = { tabId: tab.id, documentIds: [script.documentId] };
      const [selection] = await chrome.scripting.executeScript({
        target: documentTarget,
        func: (session) => globalThis.rewordEditor.capture(session),
        args: [session],
      });
      capture = selection.result;
    } catch {
      // Without access to the field, Chrome cannot verify an editable selection.
    }
  }

  const selection = info ? selectionForMenu(info, capture) : selectionForShortcut(capture);
  if (latestClick !== session || !selection) return;
  const handlesShortcut = await handlesDefaultShortcut();
  if (latestClick !== session) return;

  const previous = current;
  const port = chrome.runtime.connectNative(host);
  current = port;
  previous?.disconnect();
  let ready = false;

  port.onMessage.addListener(async (message) => {
    if (message.command === "ready") {
      ready = true;
      return;
    }
    if ((message.command !== "replace" && message.command !== "undo") || !documentTarget) return;
    let ok = false;
    try {
      const results = await chrome.scripting.executeScript({
        target: documentTarget,
        func: (command, session, text) => globalThis.rewordEditor?.[command](session, text) === true,
        args: [message.command, session, message.text ?? ""],
      });
      ok = results[0]?.result === true;
    } catch {
      // The original web document or permission may no longer be available.
    }
    if (current === port) port.postMessage({ type: "editResult", id: message.id, ok });
  });

  port.onDisconnect.addListener(async () => {
    const failed = chrome.runtime.lastError;
    if (current !== port) return;
    current = undefined;
    if (!ready && failed) {
      await chrome.tabs.create({ url: chrome.runtime.getURL("setup.html") });
    }
  });

  port.postMessage({ type: "open", ...selection, handlesShortcut });
}

function selectionForShortcut(capture) {
  if (capture?.sensitive || !capture?.text?.trim()) return;
  return { text: capture.text, editable: capture.editable === true };
}
