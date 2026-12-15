CREATE TABLE public.shop_login_sessions (
  user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  session_id uuid NOT NULL,
  signed_in_at timestamptz NOT NULL,
  device_id uuid REFERENCES public.login_devices(id) ON DELETE SET NULL,
  ended_reason text CHECK (ended_reason IN ('signed_out', 'blocked', 'inactive'))
);
ALTER TABLE public.shop_login_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shop_login_sessions FROM PUBLIC, anon, authenticated, service_role, app_rpc;

-- Keep the newest eligible existing session. Its browser will identify itself on its next app check.
INSERT INTO public.shop_login_sessions (user_id, session_id, signed_in_at)
SELECT DISTINCT ON (p.id) p.id, s.id, s.created_at
FROM public.profiles p JOIN auth.sessions s ON s.user_id = p.id
WHERE p.is_active AND p.role IN ('owner', 'manager', 'staff') AND s.created_at IS NOT NULL
  AND (s.not_after IS NULL OR s.not_after > now())
  AND (s.aal = 'aal2' OR NOT EXISTS (
    SELECT 1 FROM auth.mfa_factors f WHERE f.user_id = p.id AND f.status = 'verified'
  ))
ORDER BY p.id, s.created_at DESC, s.id DESC;

CREATE FUNCTION public._shop_session_allowed()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  SELECT CASE
    WHEN auth.uid() IS NULL THEN false
    WHEN auth.jwt() ->> 'session_id' IS NULL THEN session_user = 'postgres' AND auth.jwt() ->> 'iss' IS NULL
    WHEN p.role IN ('super_admin', 'support') THEN true
    ELSE EXISTS (
      SELECT 1 FROM public.shop_login_sessions l JOIN auth.sessions s ON s.id = l.session_id AND s.user_id = l.user_id
      WHERE l.user_id = p.id AND l.session_id = (auth.jwt() ->> 'session_id')::uuid AND l.ended_reason IS NULL
        AND (s.not_after IS NULL OR s.not_after > now())
    )
  END FROM public.profiles p WHERE p.id = auth.uid();
$$;
REVOKE ALL ON FUNCTION public._shop_session_allowed() FROM PUBLIC, anon, authenticated, app_rpc;
GRANT EXECUTE ON FUNCTION public._shop_session_allowed() TO authenticated;

-- Production Supabase user JWTs carry both iss and session_id. The issuerless case above is for SQL
-- callers that set request.jwt.claims inside the database, including the pgTAP role fixtures.
CREATE OR REPLACE FUNCTION public.current_shop_id()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  SELECT COALESCE(
    (SELECT p.shop_id
     FROM public.profiles p
     WHERE p.id = auth.uid() AND p.is_active AND p.role <> 'super_admin'
       AND public._shop_session_allowed()
       AND (p.role <> 'support' OR (public._mfa_ok() AND EXISTS (SELECT 1 FROM public.support_access a WHERE a.shop_id = p.shop_id)))
       AND EXISTS (SELECT 1 FROM public.shops s WHERE s.id = p.shop_id AND s.status = 'active')),
    public._support_visit_shop());
$$;

CREATE OR REPLACE FUNCTION public.get_my_role()
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  SELECT CASE WHEN p.role = 'support' THEN 'owner'
              WHEN p.role = 'super_admin' AND public._support_visit_shop() IS NOT NULL THEN 'owner'
              ELSE p.role END
  FROM public.profiles p
  WHERE p.id = auth.uid() AND p.is_active AND public._shop_session_allowed()
    AND (p.role IN ('super_admin', 'support') IS NOT TRUE OR public._mfa_ok())
    AND (p.role <> 'support' OR EXISTS (SELECT 1 FROM public.support_access a WHERE a.shop_id = p.shop_id))
    AND (p.role = 'super_admin'
         OR (EXISTS (SELECT 1 FROM public.shops s WHERE s.id = p.shop_id AND s.status = 'active')
             AND (p.role IN ('owner', 'support') OR p.branch_id IS NULL
                  OR EXISTS (SELECT 1 FROM public.branches b WHERE b.id = p.branch_id AND b.is_active))));
$$;

-- Profiles allow reading one's own row independently of shop membership. Apply the session check
-- there as well; the sign-in RPC reads the profile using its own narrowly scoped permissions.
CREATE POLICY shop_profile_session ON public.profiles AS RESTRICTIVE FOR SELECT TO authenticated
USING ((current_user = 'app_rpc' AND (SELECT auth.uid()) IS NULL) OR (SELECT public._shop_session_allowed()));

CREATE FUNCTION public.sync_shop_device(p_key text, p_name text, p_new_login boolean DEFAULT false)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_user uuid := auth.uid();
  v_id uuid := (auth.jwt() ->> 'session_id')::uuid;
  p public.profiles;
  l public.shop_login_sessions;
  d public.login_devices;
  v_created timestamptz;
BEGIN
  IF v_user IS NULL THEN RETURN 'signed_out'; END IF;
  -- Serializes handoffs, remote actions and profile changes for this account.
  SELECT * INTO p FROM public.profiles WHERE id = v_user FOR UPDATE;
  IF NOT FOUND OR NOT p.is_active THEN RETURN 'inactive'; END IF;
  IF p.role IN ('super_admin', 'support') THEN RETURN 'ok'; END IF;
  IF EXISTS (SELECT 1 FROM public.shops s WHERE s.id = p.shop_id AND s.status = 'suspended') THEN RETURN 'paused'; END IF;
  IF p.shop_id IS NULL OR (p.role <> 'owner' AND p.branch_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.branches b WHERE b.id = p.branch_id AND b.is_active
  )) THEN RETURN 'inactive'; END IF;
  IF v_id IS NULL THEN RETURN 'signed_out'; END IF;
  IF p_key IS NULL OR length(p_key) NOT BETWEEN 8 AND 64 THEN RAISE EXCEPTION 'Unknown device'; END IF;
  IF COALESCE(auth.jwt() ->> 'aal', 'aal1') <> 'aal2' AND EXISTS (
    SELECT 1 FROM auth.mfa_factors f WHERE f.user_id = v_user AND f.status = 'verified'
  ) THEN RETURN 'mfa'; END IF;

  SELECT * INTO d FROM public.login_devices WHERE user_id = v_user AND device_key = p_key;
  IF d.is_active IS FALSE THEN RETURN 'blocked'; END IF;
  SELECT * INTO l FROM public.shop_login_sessions WHERE user_id = v_user;
  IF l.session_id = v_id AND l.ended_reason IS NOT NULL THEN RETURN l.ended_reason; END IF;
  IF p_new_login IS NOT TRUE AND l.session_id IS DISTINCT FROM v_id THEN
    RETURN CASE WHEN l.session_id IS NULL THEN 'signed_out' ELSE 'replaced' END;
  END IF;
  IF l.session_id = v_id AND l.device_id IS NOT NULL AND l.device_id IS DISTINCT FROM d.id THEN RETURN 'signed_out'; END IF;

  SELECT s.created_at INTO v_created FROM auth.sessions s WHERE s.id = v_id AND s.user_id = v_user
    AND (s.not_after IS NULL OR s.not_after > now());
  IF v_created IS NULL THEN
    RETURN CASE WHEN l.session_id IS NOT NULL AND l.session_id <> v_id THEN 'replaced' ELSE 'signed_out' END;
  END IF;
  IF l.session_id IS NOT NULL AND (v_created, v_id) < (l.signed_in_at, l.session_id) THEN RETURN 'replaced'; END IF;
  -- A tab checking its current session can never promote an older login.
  IF l.session_id = v_id AND l.device_id IS NOT NULL THEN
    UPDATE public.login_devices SET last_seen = now() WHERE id = l.device_id AND last_seen < now() - interval '5 minutes';
    RETURN 'ok';
  END IF;

  INSERT INTO public.login_devices (shop_id, user_id, device_key, device_name)
  VALUES (p.shop_id, v_user, p_key, left(COALESCE(NULLIF(btrim(p_name), ''), 'Unknown device'), 120))
  ON CONFLICT (user_id, device_key) DO UPDATE SET last_seen = now(), device_name = EXCLUDED.device_name
  RETURNING * INTO d;

  INSERT INTO public.shop_login_sessions (user_id, session_id, signed_in_at, device_id)
  VALUES (v_user, v_id, v_created, d.id)
  ON CONFLICT (user_id) DO UPDATE SET session_id = EXCLUDED.session_id, signed_in_at = EXCLUDED.signed_in_at,
    device_id = EXCLUDED.device_id, ended_reason = NULL;
  DELETE FROM auth.sessions s WHERE s.user_id = v_user AND (s.created_at, s.id) < (v_created, v_id);
  RETURN 'ok';
END $$;
REVOKE ALL ON FUNCTION public.sync_shop_device(text, text, boolean) FROM PUBLIC, anon, authenticated, app_rpc;
GRANT EXECUTE ON FUNCTION public.sync_shop_device(text, text, boolean) TO authenticated;

-- Keep old deployed app builds working during rollout. A later auth session still wins.
CREATE OR REPLACE FUNCTION public.register_device(p_key text, p_name text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE v_result text;
BEGIN
  IF session_user = 'postgres' AND auth.jwt() ->> 'session_id' IS NULL AND auth.jwt() ->> 'iss' IS NULL THEN
    -- Issuerless SQL fixtures have no Auth session to track.
    IF auth.uid() IS NULL OR public.current_shop_id() IS NULL OR public.is_support() THEN RETURN true; END IF;
    IF p_key IS NULL OR length(p_key) NOT BETWEEN 8 AND 64 THEN RAISE EXCEPTION 'Unknown device'; END IF;
    INSERT INTO public.login_devices (shop_id, user_id, device_key, device_name)
    VALUES (public.current_shop_id(), auth.uid(), p_key, left(COALESCE(NULLIF(btrim(p_name), ''), 'Unknown device'), 120))
    ON CONFLICT (user_id, device_key) DO UPDATE SET last_seen = now(), device_name = EXCLUDED.device_name
    RETURNING CASE WHEN is_active THEN 'ok' ELSE 'blocked' END INTO v_result;
    RETURN v_result = 'ok';
  END IF;
  v_result := public.sync_shop_device(p_key, p_name, true);
  RETURN v_result IN ('ok', 'mfa');
END $$;

CREATE FUNCTION public.shop_signed_in_devices()
RETURNS TABLE (device_id uuid) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  SELECT l.device_id FROM public.shop_login_sessions l
  JOIN public.login_devices d ON d.id = l.device_id
  JOIN public.profiles p ON p.id = l.user_id AND p.is_active
  JOIN auth.sessions s ON s.id = l.session_id AND s.user_id = l.user_id
  WHERE d.shop_id = public.current_shop_id() AND public.get_my_role() = 'owner' AND NOT public.is_support()
    AND d.is_active AND l.ended_reason IS NULL AND (s.not_after IS NULL OR s.not_after > now());
$$;

CREATE FUNCTION public.sign_out_shop_device(p_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  d public.login_devices;
  v_session uuid;
BEGIN
  PERFORM public._require_real_owner();
  SELECT * INTO d FROM public.login_devices WHERE id = p_id AND shop_id = public.current_shop_id();
  IF NOT FOUND THEN RAISE EXCEPTION 'Device not found'; END IF;
  PERFORM 1 FROM public.profiles WHERE id = d.user_id AND shop_id = d.shop_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Device not found'; END IF;
  UPDATE public.shop_login_sessions SET ended_reason = 'signed_out'
  WHERE user_id = d.user_id AND device_id = d.id AND ended_reason IS NULL
    AND session_id IS DISTINCT FROM (auth.jwt() ->> 'session_id')::uuid
  RETURNING session_id INTO v_session;
  IF v_session IS NULL THEN RETURN false; END IF;
  DELETE FROM auth.sessions WHERE id = v_session AND user_id = d.user_id;
  PERFORM public._act_log(d.shop_id, NULL, 'account', 'device_signed_out', 2, 'device', d.id,
    d.device_name, format('Signed out a device (%s)', d.device_name), true);
  RETURN true;
END $$;

REVOKE ALL ON FUNCTION public.shop_signed_in_devices(), public.sign_out_shop_device(uuid) FROM PUBLIC, anon, authenticated, app_rpc;
GRANT EXECUTE ON FUNCTION public.shop_signed_in_devices(), public.sign_out_shop_device(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_device_active(p_id uuid, p_active boolean, p_master text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_try text;
  d public.login_devices;
  v_session uuid;
BEGIN
  IF public.get_my_role() IS DISTINCT FROM 'owner' OR public.is_support() THEN
    RAISE EXCEPTION 'Only the shop owner can allow or block devices';
  END IF;
  v_try := public._master_attempt(p_master);
  IF v_try = 'none' THEN RAISE EXCEPTION 'Set a master password first, in Settings'; END IF;
  IF v_try <> 'ok' THEN RETURN v_try; END IF;
  SELECT * INTO d FROM public.login_devices WHERE id = p_id AND shop_id = public.current_shop_id();
  IF NOT FOUND THEN RETURN 'ok'; END IF;
  PERFORM 1 FROM public.profiles WHERE id = d.user_id AND shop_id = d.shop_id FOR UPDATE;
  IF NOT FOUND THEN RETURN 'ok'; END IF;
  UPDATE public.login_devices SET is_active = p_active, changed_by = auth.uid(), changed_at = now()
  WHERE id = d.id AND is_active IS DISTINCT FROM p_active;
  IF p_active IS FALSE THEN
    UPDATE public.shop_login_sessions SET ended_reason = 'blocked'
    WHERE user_id = d.user_id AND device_id = d.id AND ended_reason IS NULL
    RETURNING session_id INTO v_session;
    DELETE FROM auth.sessions WHERE id = v_session AND user_id = d.user_id;
  END IF;
  RETURN 'ok';
END $$;

CREATE FUNCTION public._end_disabled_shop_sessions()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
BEGIN
  UPDATE public.shop_login_sessions SET ended_reason = 'inactive' WHERE user_id = NEW.id AND ended_reason IS NULL;
  DELETE FROM auth.sessions WHERE user_id = NEW.id;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public._end_disabled_shop_sessions() FROM PUBLIC, anon, authenticated, app_rpc;
CREATE TRIGGER end_disabled_shop_sessions AFTER UPDATE OF is_active ON public.profiles
FOR EACH ROW WHEN (OLD.is_active AND NOT NEW.is_active AND OLD.role IN ('owner', 'manager', 'staff'))
EXECUTE FUNCTION public._end_disabled_shop_sessions();

CREATE OR REPLACE FUNCTION public.shop_limit(p_shop_id uuid, p_kind text)
RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_catalog AS $$
  WITH b AS (SELECT GREATEST(1, count(*))::integer AS n FROM public.branches WHERE shop_id = p_shop_id AND is_active)
  SELECT CASE p_kind
    WHEN 'logins' THEN 5 * b.n + s.extra_logins
    WHEN 'units' THEN 600 * b.n + s.extra_units
  END FROM public.shops s, b WHERE s.id = p_shop_id;
$$;

CREATE FUNCTION public._check_branch_login_capacity()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  v_limit integer;
BEGIN
  PERFORM 1 FROM public.shops WHERE id = OLD.shop_id FOR UPDATE;
  SELECT 5 * GREATEST(1, (SELECT count(*) FROM public.branches WHERE shop_id = s.id AND is_active AND id <> OLD.id))
    + s.extra_logins INTO v_limit FROM public.shops s WHERE s.id = OLD.shop_id;
  IF (SELECT count(*) FROM public.profiles WHERE shop_id = OLD.shop_id AND is_active AND role <> 'support') > v_limit THEN
    RAISE EXCEPTION 'Closing this branch would leave more than % active logins. Switch off unused accounts or add logins first.', v_limit;
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;
REVOKE ALL ON FUNCTION public._check_branch_login_capacity() FROM PUBLIC, anon, authenticated, app_rpc;
CREATE TRIGGER check_closed_branch_login_capacity BEFORE UPDATE OF is_active ON public.branches
FOR EACH ROW WHEN (OLD.is_active AND NOT NEW.is_active) EXECUTE FUNCTION public._check_branch_login_capacity();
CREATE TRIGGER check_deleted_branch_login_capacity BEFORE DELETE ON public.branches
FOR EACH ROW WHEN (OLD.is_active) EXECUTE FUNCTION public._check_branch_login_capacity();


CREATE OR REPLACE FUNCTION public.update_shop(p_shop_id uuid, p jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_catalog AS $$
DECLARE
  s public.shops;
  v_xlogins integer;
  v_xunits integer;
  v_branches integer;
  v_logins integer;
  v_units integer;
BEGIN
  PERFORM public._require_zypher();
  SELECT * INTO s FROM public.shops WHERE id = p_shop_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Shop not found'; END IF;
  v_xlogins := COALESCE((p ->> 'extra_logins')::integer, s.extra_logins);
  v_xunits := COALESCE((p ->> 'extra_units')::integer, s.extra_units);
  IF v_xlogins < 0 OR v_xunits < 0 THEN
    RAISE EXCEPTION 'Extra logins and pieces cannot be negative';
  END IF;
  SELECT GREATEST(1, count(*)) INTO v_branches FROM public.branches WHERE shop_id = p_shop_id AND is_active;
  SELECT count(*) INTO v_logins FROM public.profiles WHERE shop_id = p_shop_id AND is_active AND role <> 'support';
  SELECT count(*) INTO v_units FROM public.units WHERE shop_id = p_shop_id AND status <> 'retired';
  IF 5 * v_branches + v_xlogins < v_logins THEN
    RAISE EXCEPTION 'The shop has % active logins; these numbers allow %', v_logins, 5 * v_branches + v_xlogins;
  END IF;
  IF 600 * v_branches + v_xunits < v_units THEN
    RAISE EXCEPTION 'The shop has % pieces of stock; these numbers allow %', v_units, 600 * v_branches + v_xunits;
  END IF;
  UPDATE public.shops SET
    name = COALESCE(NULLIF(btrim(p ->> 'name'), ''), name),
    extra_logins = v_xlogins,
    extra_units = v_xunits,
    monthly_fee = COALESCE(round((p ->> 'monthly_fee')::numeric, 2), monthly_fee),
    status = COALESCE(p ->> 'status', status),
    phone = CASE WHEN p ? 'phone' THEN NULLIF(btrim(p ->> 'phone'), '') ELSE phone END,
    email = CASE WHEN p ? 'email' THEN NULLIF(btrim(p ->> 'email'), '') ELSE email END,
    address = CASE WHEN p ? 'address' THEN NULLIF(btrim(p ->> 'address'), '') ELSE address END,
    business_types = CASE WHEN p ? 'business_types' THEN ARRAY(SELECT jsonb_array_elements_text(p -> 'business_types'))
                          ELSE business_types END,
    settings = settings || COALESCE(p -> 'settings', '{}'),
    notes = COALESCE(p ->> 'notes', notes)
  WHERE id = p_shop_id;
  -- a newly added business type gets its category
  INSERT INTO public.categories (shop_id, name, template_key)
  SELECT p_shop_id, t.name, t.key FROM public.shops s2 JOIN public.business_templates t ON t.key = ANY (s2.business_types)
  WHERE s2.id = p_shop_id AND NOT EXISTS (SELECT 1 FROM public.categories c WHERE c.shop_id = p_shop_id AND c.template_key = t.key)
  ON CONFLICT DO NOTHING;
END $$;
