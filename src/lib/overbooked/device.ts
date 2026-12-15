"use client";

import { createClient } from "@/lib/supabase/client";

// This browser's device for Admin > Devices (migration 20261101000046). The key stays across sign-outs.
const KEY = "overbooked-device";

export function deviceKey(): string {
  try {
    let k = localStorage.getItem(KEY);
    if (!k) { k = crypto.randomUUID(); localStorage.setItem(KEY, k); }
    return k;
  } catch {
    return "no-storage-device"; // private mode without storage: one shared entry per person
  }
}

// "Windows Chrome, desktop" from the user agent; brand checks go most specific first (Edge says Chrome too).
// Brave sends Chrome's exact user agent on purpose; only Brave adds navigator.brave.
export function deviceName(ua = navigator.userAgent, brave = "brave" in navigator): string {
  const os = /Android/.test(ua) ? "Android" : /iPhone|iPad|iPod/.test(ua) ? "iOS" : /Windows/.test(ua) ? "Windows"
    : /Mac OS X/.test(ua) ? "Mac" : /CrOS/.test(ua) ? "ChromeOS" : /Linux/.test(ua) ? "Linux" : "Unknown";
  const browser = brave ? "Brave" : /Edg\//.test(ua) ? "Edge" : /OPR\/|Opera/.test(ua) ? "Opera" : /SamsungBrowser/.test(ua) ? "Samsung Internet"
    : /Firefox|FxiOS/.test(ua) ? "Firefox" : /Chrome|CriOS/.test(ua) ? "Chrome" : /Safari/.test(ua) ? "Safari" : "browser";
  const kind = /iPad|Tablet/.test(ua) ? "tablet" : /Mobi|Android|iPhone/.test(ua) ? "phone" : "desktop";
  return `${os} ${browser}, ${kind}`;
}

export const DEVICE_MESSAGES = {
  blocked: "This device is blocked by your shop owner. Ask them to allow it in Admin > Devices.",
  replaced: "You signed in on another device. Sign in again to use this device.",
  signed_out: "Your device was signed out. Sign in again to continue.",
  inactive: "Your account or branch has been disabled. Contact your shop owner.",
  paused: "Your shop’s Overbooked account is paused. Contact Zypher.",
} as const;

export type DeviceNotice = keyof typeof DEVICE_MESSAGES;

export async function syncShopDevice(newLogin = false): Promise<"ok" | "mfa" | DeviceNotice> {
  const { data, error } = await createClient().rpc("sync_shop_device", {
    p_key: deviceKey(), p_name: deviceName(), p_new_login: newLogin,
  });
  // During deployment the previous database schema still supports device blocking.
  if (error?.code === "PGRST202") {
    const previous = await createClient().rpc("register_device", { p_key: deviceKey(), p_name: deviceName() });
    if (previous.error) throw previous.error;
    return previous.data === false ? "blocked" : "ok";
  }
  if (error) throw error;
  if (data === "ok" || data === "mfa" || Object.hasOwn(DEVICE_MESSAGES, data)) return data;
  throw new Error("Could not verify this device.");
}
