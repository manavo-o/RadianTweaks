// Bridges Radian (via apple-passwords's anonymous CDP debugging pipe) to Apple's helper inside headless Chrome.

import { AppleHelper, State, isAllowedOriginUrl, isValidTabId, isValidUsername, isValidPassword, isValidPin } from "./apple.js";

const apple = new AppleHelper();

function pushEvent(message) {
  if (typeof globalThis.__rtBridgePush !== "function") return;
  try {
    globalThis.__rtBridgePush(JSON.stringify(message));
  } catch {}
}

apple.onStateChange = (state) => pushEvent({ event: "state", state });
apple.onOneTimeCodeAvailable = () => pushEvent({ event: "oneTimeCodeAvailable" });

async function ensureApple() {
  await apple.connect();
}

const tabActions = new Set(["getLogins", "getPassword", "saveLogin", "getOneTimeCodes", "readOneTimeCode"]);
const usernameActions = new Set(["getPassword", "saveLogin", "readOneTimeCode"]);

async function handle(message) {
  if (!message || typeof message !== "object" || Array.isArray(message)) {
    return JSON.stringify({ ok: false, error: "invalid message" });
  }
  const { id, action, tabId, url, username, password, pin, deadlineMs } = message;
  if (!Number.isInteger(id) && !(typeof id === "string" && id.length > 0 && id.length <= 64)) {
    return JSON.stringify({ ok: false, error: "invalid id" });
  }
  const reply = (payload) => JSON.stringify({ id, ...payload });
  const reject = (error) => reply({ ok: false, error });

  if (deadlineMs !== undefined && (typeof deadlineMs !== "number" || !Number.isFinite(deadlineMs) || deadlineMs <= 0)) {
    return reject("invalid deadlineMs");
  }
  if ((tabActions.has(action) || tabId !== undefined) && !isValidTabId(tabId)) return reject("invalid tabId");
  if (tabActions.has(action) && !isAllowedOriginUrl(url)) return reject("disallowed url");
  if ((usernameActions.has(action) || username !== undefined) && !isValidUsername(username)) return reject("invalid username");
  if ((action === "saveLogin" || password !== undefined) && !isValidPassword(password)) return reject("invalid password");
  if ((action === "verifyPin" || pin !== undefined) && !isValidPin(pin)) return reject("invalid pin");
  if (message.ifNeeded !== undefined && typeof message.ifNeeded !== "boolean") return reject("invalid ifNeeded");
  if (tabActions.has(action) && !apple.ready) return reply({ ok: false, error: "not unlocked", state: apple.state });

  try {
    switch (action) {
      case "status": {
        await ensureApple();
        return reply({ ok: true, state: apple.state, hasChallenge: apple.hasChallenge, capabilities: apple.capabilities });
      }
      case "requestChallenge": {
        await ensureApple();
        await apple.requestChallenge({ ifNeeded: !!message.ifNeeded }, deadlineMs);
        return reply({ ok: true, state: apple.state, hasChallenge: apple.hasChallenge });
      }
      case "verifyPin": {
        await ensureApple();
        try {
          await apple.verifyPin(pin, deadlineMs);
          return reply({ ok: true, state: apple.state });
        } catch (error) {
          let newCode = error?.code === "challenge_reissued";
          if (error?.code === "verification_failed" && !apple.hasChallenge && apple.state === State.NeedsPin) {
            try {
              await apple.requestChallenge({}, deadlineMs);
              newCode = true;
            } catch {}
          }
          return reply({
            ok: false,
            error: error?.message === "Incorrect code." ? "Incorrect code." : "Verification failed.",
            newCode,
            state: apple.state,
          });
        }
      }
      case "cancelChallenge": {
        apple.cancelChallenge();
        return reply({ ok: true, state: apple.state });
      }
      case "lock": {
        apple.lock();
        return reply({ ok: true, state: apple.state });
      }
      case "getLogins": {
        const { logins, requiresAuth } = await apple.getLogins(tabId, url, deadlineMs);
        return reply({ ok: true, logins, requiresAuth });
      }
      case "getPassword": {
        const credential = await apple.getPasswordForLoginName(tabId, url, username, deadlineMs);
        return reply({ ok: true, ...(credential ? { credential } : {}) });
      }
      case "saveLogin": {
        const result = await apple.saveLogin(tabId, url, username, password, deadlineMs);
        return reply({ ok: true, confirmed: !!result?.confirmed });
      }
      case "getOneTimeCodes": {
        const result = await apple.getOneTimeCodes(tabId, url, deadlineMs);
        return reply({ ok: true, ...result });
      }
      case "readOneTimeCode": {
        const entries = await apple.readOneTimeCode(tabId, url, username, deadlineMs);
        return reply({ ok: true, entries });
      }
      case "launchPasswordsApp": {
        const { searchUrl, newPasswordUrl } = message;
        if (searchUrl !== undefined && !isAllowedOriginUrl(searchUrl)) return reject("disallowed url");
        if (newPasswordUrl !== undefined && !isAllowedOriginUrl(newPasswordUrl)) return reject("disallowed url");
        await ensureApple();
        apple.launchPasswordsApp({ searchUrl, newPasswordUrl });
        return reply({ ok: true });
      }
      default:
        return reply({ ok: false, error: "unknown action" });
    }
  } catch {
    return reply({ ok: false, error: "Apple Passwords request failed.", state: apple.state });
  }
}

Object.defineProperty(globalThis, "__rtBridgeHandle", { value: handle });
chrome.runtime.onSuspend?.addListener(() => apple.cancelChallenge());
chrome.alarms.create("keepalive", { periodInMinutes: 0.4 });
// Keep Apple helper warm as soon as the service worker starts.
void ensureApple().catch(() => {});
