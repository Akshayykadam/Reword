(() => {
  if (globalThis.rewordEditor) return;

  let draft;
  const focused = () => {
    let element = document.activeElement;
    while (element?.shadowRoot?.activeElement) {
      element = element.shadowRoot.activeElement;
    }
    return element;
  };

  function capture(session) {
    draft = undefined;
    const field = focused();
    if (field instanceof HTMLInputElement && field.type === "password") {
      return { text: "", editable: false, sensitive: true };
    }

    if ((field instanceof HTMLTextAreaElement || field instanceof HTMLInputElement) &&
        Number.isInteger(field.selectionStart)) {
      const { selectionStart: start, selectionEnd: end, value } = field;
      const text = value.slice(start, end);
      const editable = !field.disabled && !field.readOnly && start < end;
      if (editable) draft = { session, field, start, end, value, text };
      if (start < end) return { text, editable };
    }

    const selection = field?.getRootNode()?.getSelection?.() ?? window.getSelection();
    const text = selection?.toString() ?? "";
    if (!field?.isContentEditable || selection?.rangeCount !== 1 || selection.isCollapsed) {
      return { text, editable: false };
    }
    const range = selection.getRangeAt(0);
    const containsRange = field.contains(range.startContainer) && field.contains(range.endContainer);
    if (!containsRange || !text.trim()) return { text, editable: false };

    draft = { session, field, range: range.cloneRange(), selection, value: field.innerHTML, text };
    return { text, editable: true };
  }

  function valueOfDraft() {
    return draft.range ? draft.field.innerHTML : draft.field.value;
  }

  function replace(session, text) {
    if (draft?.session !== session || draft.after !== undefined || !draft.field.isConnected ||
        focused() !== draft.field || valueOfDraft() !== draft.value ||
        draft.field.disabled || draft.field.readOnly ||
        (draft.range && !draft.field.isContentEditable)) return false;

    if (draft.range) {
      if (draft.selection.rangeCount !== 1) return false;
      const current = draft.selection.getRangeAt(0);
      const original = draft.range;
      if (current.startContainer !== original.startContainer || current.startOffset !== original.startOffset ||
          current.endContainer !== original.endContainer || current.endOffset !== original.endOffset ||
          draft.selection.toString() !== draft.text) return false;
    } else if (draft.field.selectionStart !== draft.start || draft.field.selectionEnd !== draft.end) {
      return false;
    }

    // Chrome's native edit command dispatches input events and participates in the undo stack.
    if (!document.execCommand("insertText", false, text)) return false;
    draft.after = valueOfDraft();
    if (draft.after === draft.value) return false;
    return true;
  }

  function undo(session) {
    if (draft?.session !== session || !draft.field.isConnected || focused() !== draft.field || draft.after === undefined ||
        valueOfDraft() !== draft.after || draft.field.disabled || draft.field.readOnly ||
        (draft.range && !draft.field.isContentEditable)) return false;
    if (!document.execCommand("undo")) return false;
    const restored = valueOfDraft() === draft.value;
    draft = undefined;
    return restored;
  }

  globalThis.rewordEditor = { capture, replace, undo };
})();
