// A random ID identifies a single omnibox request. The prompt stays out of the URL.
(url, prompt) => {
    if (window !== top || !/^https:\/\/chatgpt\.com\/\?rt=[0-9a-f-]{36}$/i.test(url) ||
        location.href !== url || !prompt.trim()) return;
    const events = new AbortController();
    let timer, inserted = null;
    let openedTools = false, selectedSearch = false;

    function selectSearch(form) {
        if (selectedSearch) return;
        if (!openedTools) {
            const tools = form.querySelector('button[aria-label="Add files and more"]:enabled');
            if (!tools) return;
            openedTools = true;
            tools.click();
            return;
        }
        const items = [...document.querySelectorAll('button:enabled')].filter(button =>
            button.getClientRects().length && /^Web search(\n|$)/i.test(button.innerText));
        if (items.length !== 1) return;
        selectedSearch = true;
        items[0].click();
    }

    function stop() {
        events.abort();
        clearTimeout(timer);
        clearTimeout(deadline);
    }

    const deadline = setTimeout(stop, 15000);
    addEventListener('rt-cancel-search', stop, {signal: events.signal});
    for (const type of ['pointerdown', 'keydown', 'beforeinput', 'paste', 'drop', 'pagehide']) {
        addEventListener(type, e => { if (e.isTrusted) stop(); }, {capture: true, signal: events.signal});
    }

    function check() {
        if (events.signal.aborted || location.href !== url) return stop();
        const editors = document.querySelectorAll('main [contenteditable=true][aria-label="Ask ChatGPT"]');
        const editor = editors[0], form = editor?.closest('form');
        if (editors.length > 1 || (inserted && editor !== inserted)) return stop();
        if (form && editor.getClientRects().length) {
            if (form.querySelector('[data-testid*="attachment"], [data-system-hint-type]:not([data-system-hint-type="search"]), img, video, audio')) return stop();
            // ChatGPT renders the Web search chip as part of the editable text.
            const hint = editor.querySelector('[data-system-hint-type="search"]');
            const text = editor.innerText;
            if (hint && !text.startsWith(hint.innerText)) return stop();
            const draft = text.slice(hint ? hint.innerText.length : 0).trim();
            if (!inserted) {
                if (draft) return stop();
                if (document.readyState === 'complete' && form.querySelector('button[aria-label="Select ChatGPT model"]')) {
                    if (!hint) selectSearch(form);
                    else {
                        inserted = editor;
                        editor.focus();
                        if (!document.execCommand('insertText', false, prompt)) return stop();
                    }
                }
            } else {
                if (!hint || draft !== prompt) return stop();
                const buttons = form.querySelectorAll('button[aria-label="Send"]:enabled:not([aria-disabled=true])');
                if (buttons.length === 1 && buttons[0].getClientRects().length) {
                    stop();
                    buttons[0].click();
                    return;
                }
            }
        }
        timer = setTimeout(check, 150);
    }

    check();
}
