const config = window.AFTERWORD_VIEWER_CONFIG || {};
const audioBucket = config.audioBucket || "vault-audio";

// This page needs only two public RPCs and a private bucket download.
// Keep the recipient key out of all requests and third-party scripts.
async function request(path, body) {
  const base = new URL(config.supabaseUrl);
  if (base.protocol !== "https:") throw new Error("could_not_verify");
  const response = await fetch(new URL(path, base), {
    method: body ? "POST" : "GET",
    headers: {
      apikey: config.supabaseAnonKey,
      Authorization: "Bearer " + config.supabaseAnonKey,
      ...(body ? { "Content-Type": "application/json" } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
    credentials: "omit",
    redirect: "error",
    cache: "no-store",
    referrerPolicy: "no-referrer",
    signal: AbortSignal.timeout(30000),
  });
  if (!response.ok) throw new Error("could_not_verify");
  return body ? response.json() : response.blob();
}

const entryInput = document.getElementById("entry-id");
const keyInput = document.getElementById("security-key");
const unlockButton = document.getElementById("unlock");
const statusEl = document.getElementById("status");
const resultEl = document.getElementById("result");
const resultTitle = document.getElementById("result-title");
const resultBody = document.getElementById("result-body");
const resultActions = document.getElementById("result-actions");

let currentObjectUrl = null;
let lastSenderName = null;

const params = new URLSearchParams(window.location.search);
const entryParam = params.get("entry") || params.get("id");
if (entryParam) entryInput.value = entryParam;
if (params.has("key")) {
  params.delete("key");
  const query = params.toString();
  const sanitizedUrl = query
    ? `${window.location.pathname}?${query}`
    : window.location.pathname;
  window.history.replaceState(null, "", sanitizedUrl);
}

function setStatus(message, type = "") {
  statusEl.textContent = message;
  statusEl.className = `status ${type}`.trim();
}

function normalizeBase64(input) {
  // Strip all whitespace including non-breaking spaces that may have been
  // added when the key was fragmented in the email for deliverability.
  let normalized = input.replace(/[\s\u00a0]/g, "");
  normalized = normalized.replace(/-/g, "+").replace(/_/g, "/");
  const pad = normalized.length % 4;
  if (pad) {
    normalized += "=".repeat(4 - pad);
  }
  return normalized;
}

function base64ToBytes(value) {
  const normalized = normalizeBase64(value);
  const binary = atob(normalized);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

function decodeSecretBox(encoded) {
  const parts = encoded.split(".");
  if (parts.length !== 3) {
    throw new Error("Invalid encrypted payload.");
  }
  return {
    nonce: base64ToBytes(parts[0]),
    cipherText: base64ToBytes(parts[1]),
    tag: base64ToBytes(parts[2]),
  };
}

async function decryptPayload(encoded, keyBytes) {
  const { nonce, cipherText, tag } = decodeSecretBox(encoded);
  if (nonce.length !== 12 || tag.length !== 16 || keyBytes.length !== 32) throw new Error("decrypt_failed");
  const combined = new Uint8Array(cipherText.length + tag.length);
  combined.set(cipherText, 0);
  combined.set(tag, cipherText.length);

  const key = await crypto.subtle.importKey(
    "raw",
    keyBytes,
    { name: "AES-GCM" },
    false,
    ["decrypt"]
  );

  const decrypted = await crypto.subtle.decrypt(
    {
      name: "AES-GCM",
      iv: nonce,
      tagLength: 128,
    },
    key,
    combined
  );

  return new Uint8Array(decrypted);
}

function clearResult() {
  resultEl.classList.add("hidden");
  resultTitle.textContent = "";
  resultBody.innerHTML = "";
  resultActions.innerHTML = "";
  if (currentObjectUrl) {
    URL.revokeObjectURL(currentObjectUrl);
    currentObjectUrl = null;
  }
}

function createDownloadButton(label, blob, filename) {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = label;
  button.addEventListener("click", () => {
    const url = URL.createObjectURL(blob);
    const link = document.createElement("a");
    link.href = url;
    link.download = filename;
    link.click();
    setTimeout(() => URL.revokeObjectURL(url), 200);
  });
  return button;
}

function createReportButton(entry) {
  const button = document.createElement("button");
  button.type = "button";
  button.className = "report-button";
  button.textContent = "Report this entry";
  button.addEventListener("click", () => {
    const supportEmail = config.supportEmail || "afterword.app@gmail.com";
    const subject = encodeURIComponent(
      `Afterword Report - ${entry.title || "Untitled"}`
    );
    const details = [
      `Entry ID: ${entry.id}`,
      `Type: ${entry.data_type || "unknown"}`,
      lastSenderName ? `Sender: ${lastSenderName}` : null,
      "",
      "Please describe the issue:",
    ]
      .filter(Boolean)
      .join("\n");
    const body = encodeURIComponent(details);
    window.location.href = `mailto:${supportEmail}?subject=${subject}&body=${body}`;
  });
  return button;
}

function renderExpiredMessage(senderName) {
  resultTitle.textContent = "Message Unavailable";
  resultBody.innerHTML = "";
  resultActions.innerHTML = "";

  const intro = document.createElement("p");
  intro.textContent = "This secure transmission has expired.";

  const detail = document.createElement("p");
  const sender = senderName || "the sender";
  detail.textContent = `You are trying to access a secured message from ${sender}.`;

  const policy = document.createElement("p");
  policy.textContent =
    "To protect the sender's privacy and security, all data in this vault was configured to permanently auto-erase 30 days after delivery.";

  const finality = document.createElement("p");
  finality.textContent =
    "That time window has passed. In accordance with our time-locked security protocols, the encryption keys have been removed and the data has been permanently erased from our servers. It cannot be recovered by anyone, including our support team.";

  const rule = document.createElement("hr");

  resultBody.appendChild(intro);
  resultBody.appendChild(detail);
  resultBody.appendChild(policy);
  resultBody.appendChild(finality);
  resultBody.appendChild(rule);

  resultEl.classList.remove("hidden");
}

function renderPermanentlyDeletedMessage() {
  resultTitle.textContent = "Entry Not Found";
  resultBody.innerHTML = "";
  resultActions.innerHTML = "";

  const intro = document.createElement("p");
  intro.textContent = "This vault entry does not exist or has been permanently removed.";

  const detail = document.createElement("p");
  detail.textContent =
    "After a vault entry is delivered, it remains accessible for a 30-day grace period. Once that window closes, the entry and all associated data are permanently erased from our servers.";

  const finality = document.createElement("p");
  finality.textContent =
    "If you believe this is a mistake, please verify the Entry ID from your email. If the grace period has passed, this data cannot be recovered by anyone, including our support team.";

  const rule = document.createElement("hr");

  resultBody.appendChild(intro);
  resultBody.appendChild(detail);
  resultBody.appendChild(finality);
  resultBody.appendChild(rule);

  resultEl.classList.remove("hidden");
}

async function unlock() {
  if (unlockButton.disabled) return;
  clearResult();

  const entryId = entryInput.value.trim();
  const keyValue = keyInput.value.trim();

  if (!entryId) {
    setStatus("Please enter the Entry ID from your email.", "error");
    return;
  }

  if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(entryId)) {
    setStatus("Check the Entry ID in your email.", "error");
    return;
  }
  if (!config.supabaseUrl || !config.supabaseAnonKey) {
    setStatus("This viewer is temporarily unavailable. Please try again later.", "error");
    return;
  }

  setStatus("Unlocking vault…");
  unlockButton.disabled = true;

  try {
    const entryStatus = await request(
      "/rest/v1/rpc/viewer_entry_status",
      { entry_id: entryId }
    );


    // Entry and tombstone both deleted (grace period fully expired and cleaned up)
    if (!entryStatus || !entryStatus.state) {
      renderPermanentlyDeletedMessage();
      setStatus("This entry has been permanently removed.", "error");
      return;
    }

    if (entryStatus?.state === "expired") {
      renderExpiredMessage(entryStatus.sender_name);
      setStatus("This transmission has expired.", "error");
      return;
    }

    if (entryStatus.state !== "available") {
      throw new Error("unavailable");
    }

    lastSenderName = entryStatus?.sender_name || null;

    if (!keyValue) {
      setStatus("Please enter the Security Key from your email.", "error");
      return;
    }

    let keyBytes;
    try {
      keyBytes = base64ToBytes(keyValue);
      if (keyBytes.length !== 32) throw new Error("invalid_key_format");
    } catch (_) {
      throw new Error("invalid_key_format");
    }

    const entry = await request("/rest/v1/rpc/viewer_get_entry", {
      entry_id: entryId,
    });

    if (!entry) {
      throw new Error("not_found");
    }

    if (entry.id.toLowerCase() !== entryId.toLowerCase() ||
        !(entry.status === "sent" || (entry.status === "active" && entry.entry_mode === "recurring"))) {
      throw new Error("unavailable");
    }

    resultTitle.textContent = entry.title || "Untitled";

    // Show sender metadata
    const metaEl = document.getElementById("result-meta");
    if (metaEl) {
      const parts = [];
      if (lastSenderName) parts.push(`From ${lastSenderName}`);
      if (entry.data_type === "audio") parts.push("Audio message");
      metaEl.textContent = parts.join(" · ") || "";
    }

    if (entry.data_type === "audio") {
      if (!entry.audio_file_path) {
        throw new Error("audio_missing");
      }
      const parts = entry.audio_file_path.split("/");
      if (parts.length !== 2 || parts.some(part => !/^[a-f0-9_-]+(?:\.enc)?$/i.test(part))) {
        throw new Error("audio_missing");
      }
      const audioBlob = await request("/storage/v1/object/authenticated/" +
        encodeURIComponent(audioBucket) + "/" + parts.map(encodeURIComponent).join("/"));
      let decryptedBytes;
      try {
        const encryptedText = await audioBlob.text();
        decryptedBytes = await decryptPayload(encryptedText, keyBytes);
      } catch (_) {
        throw new Error("decrypt_failed");
      }

      const audio = document.createElement("audio");
      audio.controls = true;
      const decryptedBlob = new Blob([decryptedBytes], { type: "audio/mp4" });
      currentObjectUrl = URL.createObjectURL(decryptedBlob);
      audio.src = currentObjectUrl;
      resultBody.appendChild(audio);

      resultActions.appendChild(
        createDownloadButton("Download Audio", decryptedBlob, "afterword.m4a")
      );
    } else {
      let decoded;
      try {
        const decryptedBytes = await decryptPayload(
          entry.payload_encrypted,
          keyBytes
        );
        decoded = new TextDecoder().decode(decryptedBytes);
      } catch (_) {
        throw new Error("decrypt_failed");
      }

      const text = document.createElement("pre");
      text.textContent = decoded;
      resultBody.appendChild(text);

      const textBlob = new Blob([decoded], { type: "text/plain" });
      resultActions.appendChild(
        createDownloadButton("Download Text", textBlob, "afterword.txt")
      );
    }

    resultActions.appendChild(createReportButton(entry));

    resultEl.classList.remove("hidden");
    setStatus("Vault unlocked.", "success");
    if (typeof window._orbPulseVerified === 'function') window._orbPulseVerified();
  } catch (error) {
    const msg = error.message || "";
    const friendly = {
      could_not_verify: "Unable to verify this entry. Please check the Entry ID and try again.",
      invalid_key_format: "The security key format is invalid. Please copy the full key from your email.",
      audio_missing: "The audio file for this entry could not be found.",
      decrypt_failed: "Unable to decrypt this message. Please make sure you entered the correct Security Key from your email.",
      not_found: "No entry found with this ID. Please check the Entry ID from your email.",
      unavailable: "This entry is not yet available for viewing. It may still be processing.",
    };
    setStatus(friendly[msg] || "Something went wrong. Please check your Entry ID and Security Key and try again.", "error");
  } finally {
    keyInput.value = "";
    unlockButton.disabled = false;
  }
}

unlockButton.addEventListener("click", unlock);
entryInput.addEventListener("keydown", (e) => { if (e.key === "Enter") unlock(); });
keyInput.addEventListener("keydown", (e) => { if (e.key === "Enter") unlock(); });


window.addEventListener("pagehide", () => {
  keyInput.value = "";
  clearResult();
});
