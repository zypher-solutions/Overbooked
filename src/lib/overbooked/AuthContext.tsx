"use client";

import { createContext, useContext, useEffect, useRef, useState, ReactNode } from "react";
import { User, Session } from "@supabase/supabase-js";
import { createClient } from "@/lib/supabase/client";
import { toast } from "sonner";
import { setShopBrand } from "./brand";
import { syncShopDevice } from "./device";
import { cartStorageKey } from "@/modules/clothing/cart-storage";
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";

interface Profile {
  id: string;
  full_name: string;
  role: "super_admin" | "manager" | "owner" | "staff" | "support";
  branch_id: string | null;
  is_active: boolean;
  shop_id: string | null;
  username: string | null;              // a username login (migration 049), else null
  must_change_password: boolean;        // given a temporary password: ShopShell sends them to choose their own
}

export interface Shop {
  id: string;
  name: string;
  slug: string;
  token_prefix: string;
  extra_logins: number;
  extra_units: number;
  status: "active" | "suspended";
  paid_until: string | null;
  monthly_fee: number;
  logo_url: string | null;
  phone: string | null;
  email: string | null;
  address: string | null;
  gstin: string | null;
  city?: string | null;
  state?: string | null;
  pincode?: string | null;
  timezone: string;
  business_types: string[];
  /** policies and feature switches: grace_minutes, check_in_time, check_out_time, require_licence, features */
  settings: Record<string, any>;
}

interface AuthContextValue {
  session: Session | null;
  user: User | null;
  profile: Profile | null;
  /** The signed-in person's shop (none for Zypher admins, who work in the console). */
  shop: Shop | null;
  isLoading: boolean;
  signOut: () => Promise<void>;
}

const AuthContext = createContext<AuthContextValue | undefined>(undefined);

// the booking form keeps a draft per shop in this tab (see app/(shop)/book)
function clearBookingDrafts() {
  try {
    Object.keys(sessionStorage).filter((k) => k.startsWith("ob_booking_")).forEach((k) => sessionStorage.removeItem(k));
  } catch { /* storage unavailable */ }
}

export function AuthProvider({ children }: { children: ReactNode }) {
  const [session, setSession] = useState<Session | null>(null);
  const [user, setUser] = useState<User | null>(null);
  const [profile, setProfile] = useState<Profile | null>(null);
  const [shop, setShop] = useState<Shop | null>(null);
  const [isLoading, setIsLoading] = useState(true);

  const supabase = createClient();
  const [notice, setNotice] = useState<"session" | "deactivated" | "paused" | "no_consent" | null>(null);
  // True while we end the session ourselves, so SIGNED_OUT is not reported as a lost session.
  const endingOnPurpose = useRef(false);
  const userIdRef = useRef<string | null>(null);
  // True from sign-in until the account/branch check finishes, so a blocked user never sees the app shell.
  const [checking, setChecking] = useState(false);

  useEffect(() => {
    let mounted = true;
    let verifying = false;
    let endingDeviceSession = false;
    let loadedUser: string | null = null;
    const onAuthScreen = () => /^\/(login|mfa|welcome)(\/|$)/.test(window.location.pathname);

    async function checkDevice(userId: string) {
      if (onAuthScreen() || verifying || endingDeviceSession) return false;
      verifying = true;
      try {
        const device = await syncShopDevice();
        if (!mounted || userIdRef.current !== userId) return false;
        if (device === "ok") return true;
        if (device === "mfa") {
          window.location.replace("/mfa");
          return false;
        }
        endingDeviceSession = true;
        endingOnPurpose.current = true;
        setChecking(true);
        await supabase.auth.signOut({ scope: "local" });
        window.location.replace(`/login?device=${device}`);
      } catch {
        // Retry on focus or the next check. Database access still requires the current session.
      } finally {
        verifying = false;
      }
      return false;
    }

    // Loads the profile; an inactive account is signed out (this device only) with a notice.
    async function fetchProfile(userId: string) {
      if (!await checkDevice(userId)) return;
      const { data: profileData } = await supabase
        .from("profiles")
        .select("*")
        .eq("id", userId)
        .single();
      if (!mounted || !profileData) return;
      // a Zypher admin has a shop only while visiting one as support (owner's consent is checked by the database)
      const shopId = profileData.role === "super_admin"
        ? ((await supabase.rpc("current_shop_id")).data as string | null)
        : profileData.shop_id;
      // the shop and the role are asked together, not one after the other
      const roleCall = profileData.is_active === false ? Promise.resolve({ data: null }) : supabase.rpc("get_my_role");
      const { data: shopData } = shopId
        ? await supabase.from("shops").select("id, name, slug, token_prefix, business_types, phone, email, address, city, state, pincode, gstin, logo_url, timezone, extra_logins, extra_units, status, paid_until, monthly_fee, settings, created_at").eq("id", shopId).maybeSingle()
        : { data: null };
      if (!mounted) return;
      // a suspended shop locks out its people; Zypher staff can still open it
      if (profileData.role !== "super_admin" && shopData?.status === "suspended") {
        endingOnPurpose.current = true;
        setNotice("paused");
        await supabase.auth.signOut({ scope: "local" });
        return;
      }
      // get_my_role() is null for staff whose branch is inactive (derived lockout, see branch_lifecycle migration).
      const { data: role } = await roleCall;
      if (!mounted) return;
      // Zypher staff and support logins have no role until they pass two-step sign-in: send them there, do not sign them out
      if (!role && profileData.is_active !== false) {
        const { data: needsCode } = await supabase.rpc("mfa_required");
        if (!mounted) return;
        if (needsCode) {
          // /welcome sends them to /mfa itself once the password is saved
          const path = window.location.pathname;
          if (!path.startsWith("/mfa") && !path.startsWith("/welcome")) window.location.replace("/mfa");
          return;
        }
      }
      if (profileData.is_active === false || !role) {
        // a support login whose shop owner has not switched Zypher support on
        const { data: waiting } = profileData.role === "support" ? await supabase.rpc("support_waiting_for_consent") : { data: false };
        if (!mounted) return;
        endingOnPurpose.current = true;
        setNotice(waiting ? "no_consent" : "deactivated");
        await supabase.auth.signOut({ scope: "local" });
        return;
      }
      setShopBrand(shopData?.name);
      setShop((shopData as Shop) ?? null);
      setProfile(profileData as Profile);
      loadedUser = userId;
    }

    async function loadAuth() {
      try {
        const { data: { session } } = await supabase.auth.getSession();
        
        if (session && mounted) {
          setSession(session);
          setUser(session.user);
          userIdRef.current = session.user.id;
          await fetchProfile(session.user.id);
        }
      } catch (error) {
        console.error("Error loading auth:", error);
      } finally {
        if (mounted) setIsLoading(false);
      }
    }

    loadAuth();

    // Not async and no Supabase calls inside: awaiting here can deadlock the auth client.
    const { data: { subscription } } = supabase.auth.onAuthStateChange((event, currentSession) => {
      if (currentSession) {
        // Supabase repeats SIGNED_IN for the same person whenever the tab is opened again. That is not a new sign-in:
        // hiding the app for the check would blank the page and throw away what was on it, so only a different person gets the check.
        const alreadyIn = userIdRef.current === currentSession.user.id;
        setSession(currentSession);
        setUser(currentSession.user);
        userIdRef.current = currentSession.user.id;

        // Re-fetch profile on sign-in
        if (event === "SIGNED_IN" && !onAuthScreen()) {
          const uid = currentSession.user.id;
          if (alreadyIn) {
            setTimeout(() => { void fetchProfile(uid); }, 0); // quietly, the screen stays as it is
          } else {
            setChecking(true);
            setTimeout(() => { void fetchProfile(uid).finally(() => setChecking(false)); }, 0);
          }
        }
      } else {
        setSession(null);
        setUser(null);
        setProfile(null);
        setShop(null);
        setShopBrand(null);
        userIdRef.current = null;
        if (event === "SIGNED_OUT") {
          clearBookingDrafts();
          if (!endingOnPurpose.current) setNotice("session");
        }
      }
      setIsLoading(false);
    });

    // Pick up role / branch / active changes made while this tab was in the background.
    const onFocus = () => { if (userIdRef.current) void fetchProfile(userIdRef.current); };
    const onVisible = () => { if (document.visibilityState === "visible") onFocus(); };
    const checkInterval = window.setInterval(() => {
      const uid = userIdRef.current;
      if (!uid || document.visibilityState !== "visible") return;
      if (uid === loadedUser) void checkDevice(uid);
      else void fetchProfile(uid);
    }, 15_000);
    window.addEventListener("focus", onFocus);
    document.addEventListener("visibilitychange", onVisible);

    return () => {
      mounted = false;
      subscription.unsubscribe();
      window.removeEventListener("focus", onFocus);
      document.removeEventListener("visibilitychange", onVisible);
      window.clearInterval(checkInterval);
    };
  }, [supabase]);

  const signOut = async () => {
    // Sign out first: if the network is down the session survives, so keep the draft and say so.
    endingOnPurpose.current = true;
    // signing out ends a Zypher support visit too
    if (profile?.role === "super_admin") await supabase.rpc("leave_support").then(() => undefined, () => undefined);
    const { error } = await supabase.auth.signOut({ scope: "local" });
    if (error) {
      endingOnPurpose.current = false;
      toast.error("Could not sign out. Check your connection and try again.");
      return;
    }
    clearBookingDrafts();
    if (shop && profile) {
      try { localStorage.removeItem(cartStorageKey(shop.id, profile.id)); } catch { /* storage unavailable */ }
    }
    window.location.href = "/login";
  };


  return (
    <AuthContext.Provider value={{ session, user, profile, shop, isLoading, signOut }}>
      {checking || notice === "deactivated" || notice === "paused" || notice === "no_consent" ? null : children}
      <AlertDialog open={notice !== null}>
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>
              {notice === "deactivated" ? "Account deactivated" : notice === "no_consent" ? "No access to this shop" : notice === "paused" ? "Account paused" : "Session ended"}
            </AlertDialogTitle>
            <AlertDialogDescription>
              {notice === "deactivated"
                ? "Your account or your branch has been deactivated. Contact the owner."
                : notice === "no_consent"
                  ? "The shop owner has not allowed Zypher support access. Ask them to switch it on in Account settings."
                  : notice === "paused"
                  ? "Your shop's Overbooked account is paused. Please contact Zypher."
                  : "Your session ended, please sign in again."}
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogAction onClick={() => { window.location.href = "/login"; }}>Go to sign in</AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </AuthContext.Provider>
  );
}

export function useAuth() {
  const context = useContext(AuthContext);
  if (context === undefined) {
    throw new Error("useAuth must be used within an AuthProvider");
  }
  return context;
}
