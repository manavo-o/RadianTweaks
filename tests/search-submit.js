import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const source = fs.readFileSync('src/dylib/Patches/SearchRouter/submit.js', 'utf8');
const url = 'https://chatgpt.com/?rt=0f21c1cc-de0a-4aa8-a19c-cc7223022345';
const prompt = 'a+b & #🦀';

function run({href = url, requestURL = url, draft = '', edit = false, cancel = false, toggleOff = false, attachment = false, available = true, removeHint = false} = {}) {
    const events = {};
    let clicks = 0, tick, stopped = false;
    const visible = () => [{}];
    const button = { getClientRects: visible, click() { clicks++; } };
    let hint, opened = false;
    const tools = { click() { opened = true; } };
    const search = { getClientRects: visible, innerText: 'Web search\nFind real-time news', click() {
        hint = { innerText: 'Web search' };
        editor.innerText = 'Web search ';
    }};
    const form = {
        querySelector: selector => selector.includes('Add files') ? tools : selector.startsWith('button') || attachment,
        querySelectorAll: () => [button],
    };
    const editor = { innerText: draft, querySelector: () => hint, closest: () => form, focus() {}, getClientRects: visible };
    const context = {
        AbortController,
        location: { href },
        top: null,
        window: null,
        document: {
            readyState: 'complete',
            querySelectorAll: selector => selector === 'button:enabled' ? (available && opened ? [search] : []) : [editor],
            execCommand(cmd, _, text) {
                assert.equal(cmd, 'insertText');
                editor.innerText += text;
                return true;
            },
        },
        setTimeout(fn, ms) { if (ms < 1000) tick = fn; },
        clearTimeout() { stopped = true; },
        addEventListener(type, fn) { events[type] = fn; },
    };
    context.window = context;
    context.top = context;
    const script = vm.runInNewContext('(' + source + ')', context);
    script(requestURL, prompt);
    if (cancel) events.keydown?.({ isTrusted: true });
    if (toggleOff) events['rt-cancel-search']?.();
    for (let i = 0; i < 4; i++) {
        if (i === 2 && edit) editor.innerText = 'edited';
        if (i === 2 && removeHint) hint = null;
        tick?.();
    }
    return { clicks, text: editor.innerText, stopped };
}

assert.deepEqual(run(), { clicks: 1, text: 'Web search ' + prompt, stopped: true });
for (const href of ['https://chatgpt.com/', 'https://chatgpt.com/?q=why', url.replace('chatgpt.com', 'example.org')]) {
    assert.equal(run({ href, requestURL: href }).clicks, 0);
}
assert.equal(run({ href: 'https://chatgpt.com/' }).clicks, 0);
assert.equal(run({ draft: 'unsent' }).text, 'unsent');
for (const opts of [{ available: false }, { removeHint: true }, { draft: prompt }, { attachment: true }, { cancel: true }, { toggleOff: true }, { edit: true }]) {
    assert.equal(run(opts).clicks, 0);
}
console.log('✓ ChatGPT autosend, draft protection and cancellation');
