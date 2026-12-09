import { timingSafeEqual } from "node:crypto";
import { NextResponse, type NextRequest } from "next/server";
import { createAdminClient } from "@/lib/supabase/admin";

// Daily (vercel.json): deletes pickup/return photos of bookings that ended 90+ days ago with the deposit settled.
// The database lists them (handover_photos_due, migration 054); files can only be deleted through the Storage API.
// Vercel Cron sends "Authorization: Bearer <CRON_SECRET>"; without CRON_SECRET set, nothing runs.
export async function GET(request: NextRequest) {
  const secret = process.env.CRON_SECRET;
  const sent = Buffer.from(request.headers.get("authorization") ?? "");
  const expected = Buffer.from(`Bearer ${secret}`);
  if (!secret || sent.length !== expected.length || !timingSafeEqual(sent, expected)) {
    return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
  }
  const admin = createAdminClient();
  let checks = 0;
  let files = 0;
  // batches of 200 checks; stop after 10 so one run stays short (the rest go tomorrow)
  for (let round = 0; round < 10; round++) {
    const { data, error } = await admin.rpc("handover_photos_due", { p_limit: 200 });
    if (error) return NextResponse.json({ error: error.message, checks, files }, { status: 500 });
    const due = (data ?? []) as { check_id: string; photo_paths: string[] }[];
    if (due.length === 0) break;
    const paths = due.flatMap((d) => d.photo_paths);
    // files first: if this fails, the paths stay and tomorrow's run tries again (removing a missing file is not an error)
    const removed = await admin.storage.from("rental_photos").remove(paths);
    if (removed.error) return NextResponse.json({ error: removed.error.message, checks, files }, { status: 500 });
    const cleared = await admin.rpc("clear_handover_photos", { p_check_ids: due.map((d) => d.check_id) });
    if (cleared.error) return NextResponse.json({ error: cleared.error.message, checks, files }, { status: 500 });
    checks += due.length;
    files += paths.length;
  }
  return NextResponse.json({ checks, files });
}
