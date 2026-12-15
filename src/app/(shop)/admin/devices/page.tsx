"use client";

import { useCallback, useEffect, useState } from "react";
import Link from "next/link";
import { Search } from "lucide-react";
import { toast } from "sonner";
import { cn } from "@/lib/utils";
import { createClient } from "@/lib/supabase/client";
import { call } from "@/lib/shop/api";
import { errorText, fmtDateTime } from "@/lib/shop/format";
import { useShop } from "@/lib/shop/ShopContext";
import { useAuth } from "@/lib/overbooked/AuthContext";
import { deviceKey } from "@/lib/overbooked/device";
import { PasswordField } from "@/components/overbooked/PasswordField";
import { Switch } from "@/components/ui/switch";
import { Empty, Modal, PageHeader, Panel, ghostButtonClass, goldButtonClass, inputClass, tableWrap, theadClass } from "@/components/shop/ui";

// Admin > Devices: every browser each person signed in from (migration 20261101000046). The owner can block one;
// switching needs the shop's master password. Only the owner sees this page.

interface Device {
  id: string;
  device_key: string;
  device_name: string;
  is_active: boolean;
  first_seen: string;
  last_seen: string;
  user_id: string;
  profiles: { full_name: string; role: string } | null;
}

export default function DevicesPage() {
  const { isOwner, isSupport } = useShop();
  const { profile } = useAuth();
  const [rows, setRows] = useState<Device[] | null>(null);
  const [signedIn, setSignedIn] = useState<Set<string>>(new Set());
  const [hasMaster, setHasMaster] = useState(true);
  const [q, setQ] = useState("");
  const [flip, setFlip] = useState<Device | null>(null);
  const [signOutTarget, setSignOutTarget] = useState<Device | null>(null);
  const [master, setMaster] = useState("");
  const [busy, setBusy] = useState(false);
  const mine = typeof window === "undefined" ? "" : deviceKey();

  const load = useCallback(async () => {
    const supabase = createClient();
    const [d, m, active] = await Promise.all([
      supabase.from("login_devices")
        .select("id, device_key, device_name, is_active, first_seen, last_seen, user_id, profiles!login_devices_user_id_fkey(full_name, role)")
        .order("last_seen", { ascending: false }),
      supabase.rpc("has_master_password"),
      supabase.rpc("shop_signed_in_devices"),
    ]);
    if (d.error) toast.error(errorText(d.error));
    setRows((d.data ?? []) as unknown as Device[]);
    setHasMaster(m.data !== false);
    if (active.error) toast.error("Could not load signed-in devices.");
    setSignedIn(new Set(((active.data ?? []) as { device_id: string }[]).map((row) => row.device_id)));
  }, []);
  useEffect(() => { void load(); }, [load]);

  if (!isOwner || isSupport) return <Panel><p className="text-sm text-muted-foreground">Only the owner can see the devices.</p></Panel>;

  const term = q.trim().toLowerCase();
  const visible = (rows ?? []).filter((r) => !term || `${r.device_name} ${r.profiles?.full_name ?? ""}`.toLowerCase().includes(term));

  const save = async () => {
    if (!flip) return;
    setBusy(true);
    try {
      // a wrong try is counted, so the database answers instead of raising (migration 050)
      const result = await call<string>("set_device_active", { p_id: flip.id, p_active: !flip.is_active, p_master: master });
      if (result === "locked") return void toast.error("Too many wrong tries. The master password is locked for 15 minutes.");
      if (result === "wrong") return void toast.error("That is not the master password. 5 wrong tries lock it for 15 minutes.");
      toast.success(flip.is_active ? "Device blocked and signed out" : "Device allowed");
      setFlip(null);
      await load();
    } catch (e) {
      toast.error(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const signOutDevice = async () => {
    if (!signOutTarget) return;
    setBusy(true);
    try {
      const ended = await call<boolean>("sign_out_shop_device", { p_id: signOutTarget.id });
      toast.success(ended ? "Device signed out" : "This device is already signed out");
      setSignOutTarget(null);
      await load();
    } catch (error) {
      toast.error(errorText(error));
    } finally {
      setBusy(false);
    }
  };

  return (
    <>
      <PageHeader title="Devices" subtitle="Each login can be signed in on one device at a time." />
      <Panel>
        {!hasMaster ? (
          <p className="mb-4 rounded-lg border border-gold/40 bg-gold/5 px-4 py-3 text-sm">
            Set a master password in <Link href="/settings" className="underline">Settings</Link> before you block or allow a device.
          </p>
        ) : null}
        <div className="relative mb-4 max-w-sm">
          <Search className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
          <input className={cn(inputClass, "pl-9")} placeholder="Search device or person" value={q} onChange={(e) => setQ(e.target.value)} aria-label="Search devices" />
        </div>
        {rows === null ? <p className="text-sm text-muted-foreground">Loading...</p> : !visible.length ? (
          <Empty>{term ? `No device matches "${q}".` : "No devices yet. They appear when people sign in."}</Empty>
        ) : (
          <div className={tableWrap}>
            <table className="w-full text-sm">
              <thead className={theadClass}>
                <tr>
                  <th className="px-4 py-2 text-left">Device</th>
                  <th className="px-4 py-2 text-left">Person</th>
                  <th className="px-4 py-2 text-left">Last used</th>
                  <th className="px-4 py-2 text-left">First used</th>
                  <th className="px-4 py-2 text-center">Allowed</th>
                  <th className="px-4 py-2 text-left">Session</th>
                </tr>
              </thead>
              <tbody>
                {visible.map((r) => {
                  const here = r.user_id === profile?.id && r.device_key === mine;
                  return (
                    <tr key={r.id} className="border-t border-border">
                      <td className="px-4 py-3">
                        {r.device_name}
                        {here ? <span className="ml-2 text-xs text-gold">this device</span> : null}
                      </td>
                      <td className="px-4 py-3">{r.profiles?.full_name ?? "Removed person"}</td>
                      <td className="px-4 py-3 whitespace-nowrap">{fmtDateTime(r.last_seen)}</td>
                      <td className="px-4 py-3 whitespace-nowrap">{fmtDateTime(r.first_seen)}</td>
                      <td className="px-4 py-3 text-center">
                        {/* blocking the device in your hand would sign you out mid-change */}
                        <Switch checked={r.is_active} disabled={busy || here || !hasMaster}
                          aria-label={`${r.is_active ? "Block" : "Allow"} ${r.device_name} of ${r.profiles?.full_name ?? "removed person"}`}
                          onCheckedChange={() => { setMaster(""); setFlip(r); }} />
                      </td>
                      <td className="px-4 py-3 whitespace-nowrap">
                        {signedIn.has(r.id) ? <div className="flex items-center gap-2">
                          <span>Signed in</span>
                          {here ? null : <button className={ghostButtonClass} disabled={busy} onClick={() => setSignOutTarget(r)}>Sign out</button>}
                        </div> : <span className="text-muted-foreground">Signed out</span>}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </Panel>

      <Modal open={!!flip} onClose={() => setFlip(null)}
        title={flip?.is_active ? "Block this device" : "Allow this device"}
        description={flip ? `${flip.device_name} of ${flip.profiles?.full_name ?? "a removed person"}` : undefined}
        footer={<button className={goldButtonClass} disabled={busy || !master} onClick={() => void save()}>{busy ? "Saving..." : flip?.is_active ? "Block" : "Allow"}</button>}>
        <form onSubmit={(e) => { e.preventDefault(); void save(); }}>
          <PasswordField id="device-master" label="Master password" value={master} onChange={setMaster} autoComplete="off" />
        </form>
      </Modal>
      <Modal open={!!signOutTarget} onClose={() => { if (!busy) setSignOutTarget(null); }}
        title="Sign out this device?"
        description={signOutTarget ? `${signOutTarget.device_name} · ${signOutTarget.profiles?.full_name ?? "Removed person"}` : undefined}
        footer={<><button className={ghostButtonClass} disabled={busy} onClick={() => setSignOutTarget(null)}>Cancel</button>
          <button className={goldButtonClass} disabled={busy} onClick={() => void signOutDevice()}>{busy ? "Signing out…" : "Sign out device"}</button></>}>
        <p className="text-sm text-muted-foreground">The person can sign in again on this device.</p>
      </Modal>
    </>
  );
}
