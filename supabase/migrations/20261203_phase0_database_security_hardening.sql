-- =========================================================================
-- TotoAfya Digital — Phase 0: Database Security Hardening
-- Migration: 20261203_phase0_database_security_hardening.sql
--
-- Hardens:
--   1. Trusted role & facility identity resolution (no user_metadata trust;
--      authoritative DB lookup so suspended staff lose access immediately)
--   2. apply_offline_mutations() converted to SECURITY INVOKER with explicit
--      caller/role/facility/ownership validation and strict column allowlists
--   3. RLS policies across facilities, nurses, mothers, children, anc_visits,
--      growth_records, immunizations, milestones, ai_alerts,
--      developer_concerns, temporary_grants, applied_mutations
--   4. Column-protection triggers on nurses & mothers (prevents role,
--      facility_id, status, risk_level, and plaintext pin_code tampering)
--   5. audit_logs RLS enabled + server-side clinical audit triggers
--   6. SECURITY DEFINER hardening (SET search_path = public, auth.uid()
--      binding in verify_and_activate_mother, restricted EXECUTE privileges)
-- =========================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- -------------------------------------------------------------------------
-- 1. TRUSTED ROLE, FACILITY & COUNTY RESOLUTION
-- -------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.get_user_role()
RETURNS public.app_role AS $$
DECLARE
    v_nurse_status TEXT;
    v_nurse_role public.app_role;
    v_app_role TEXT;
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN NULL;
    END IF;

    -- 1. Authoritative staff lookup: if a staff record exists, its status MUST be active.
    --    A suspended or pending_activation staff member gets NULL (never falls back to mother/JWT).
    SELECT status, role INTO v_nurse_status, v_nurse_role
    FROM public.nurses
    WHERE user_id = auth.uid()
    LIMIT 1;

    IF FOUND THEN
        IF v_nurse_status = 'active' THEN
            RETURN v_nurse_role;
        END IF;
        RETURN NULL;
    END IF;

    -- 2. Authoritative mother lookup
    IF EXISTS (SELECT 1 FROM public.mothers WHERE user_id = auth.uid()) THEN
        RETURN 'mother'::public.app_role;
    END IF;

    -- 3. Server-controlled app_metadata ONLY (never user_metadata) for platform admins
    --    that do not have a row in public.nurses or public.mothers.
    v_app_role := auth.jwt() -> 'app_metadata' ->> 'role';
    IF v_app_role = 'super_admin' THEN
        RETURN 'super_admin'::public.app_role;
    ELSIF v_app_role = 'moh_admin' THEN
        RETURN 'moh_admin'::public.app_role;
    END IF;

    RETURN NULL;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public;


CREATE OR REPLACE FUNCTION public.get_user_facility_id()
RETURNS UUID AS $$
DECLARE
    v_nurse_status TEXT;
    v_facility_id UUID;
    v_jwt_facility TEXT;
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN NULL;
    END IF;

    -- 1. Active staff facility
    SELECT status, facility_id INTO v_nurse_status, v_facility_id
    FROM public.nurses
    WHERE user_id = auth.uid()
    LIMIT 1;

    IF FOUND THEN
        IF v_nurse_status = 'active' THEN
            RETURN v_facility_id;
        END IF;
        RETURN NULL;
    END IF;

    -- 2. Mother registration facility
    SELECT facility_id INTO v_facility_id
    FROM public.mothers
    WHERE user_id = auth.uid()
    LIMIT 1;

    IF v_facility_id IS NOT NULL THEN
        RETURN v_facility_id;
    END IF;

    -- 3. Server-controlled app_metadata fallback only if no DB profile exists
    v_jwt_facility := auth.jwt() -> 'app_metadata' ->> 'facility_id';
    IF v_jwt_facility IS NOT NULL AND v_jwt_facility <> '' THEN
        RETURN v_jwt_facility::UUID;
    END IF;

    RETURN NULL;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public;


CREATE OR REPLACE FUNCTION public.get_staff_county()
RETURNS TEXT AS $$
DECLARE
    v_county TEXT;
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN NULL;
    END IF;

    SELECT county INTO v_county
    FROM public.nurses
    WHERE user_id = auth.uid() AND status = 'active'
    LIMIT 1;

    RETURN v_county;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public;


-- -------------------------------------------------------------------------
-- 2. SENSITIVE COLUMN PROTECTION TRIGGERS (nurses & mothers)
-- -------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.protect_nurses_sensitive_columns()
RETURNS TRIGGER AS $$
DECLARE
    v_caller_role public.app_role;
    v_caller_facility UUID;
BEGIN
    -- Allow system/superuser/trigger-internal contexts (no JWT uid, e.g. migrations/auth hooks)
    IF auth.uid() IS NULL THEN
        RETURN NEW;
    END IF;

    v_caller_role := public.get_user_role();
    v_caller_facility := public.get_user_facility_id();

    IF v_caller_role = 'super_admin'::public.app_role THEN
        RETURN NEW;
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF v_caller_role = 'facility_admin'::public.app_role THEN
            IF NEW.facility_id IS DISTINCT FROM v_caller_facility THEN
                RAISE EXCEPTION 'Facility admin cannot assign staff to another facility';
            END IF;
            IF NEW.role IN ('super_admin'::public.app_role, 'moh_admin'::public.app_role, 'county_admin'::public.app_role) THEN
                RAISE EXCEPTION 'Facility admin cannot assign privileged platform or county roles';
            END IF;
            RETURN NEW;
        END IF;
        RAISE EXCEPTION 'Unauthorized nurse record creation';
    END IF;

    -- TG_OP = 'UPDATE'
    IF v_caller_role = 'facility_admin'::public.app_role AND OLD.facility_id = v_caller_facility THEN
        IF NEW.facility_id IS DISTINCT FROM OLD.facility_id THEN
            RAISE EXCEPTION 'Facility admin cannot transfer staff to another facility';
        END IF;
        IF NEW.role IN ('super_admin'::public.app_role, 'moh_admin'::public.app_role, 'county_admin'::public.app_role) THEN
            RAISE EXCEPTION 'Facility admin cannot escalate staff to privileged platform or county roles';
        END IF;
        IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
            RAISE EXCEPTION 'Cannot reassign nurse user_id';
        END IF;
        RETURN NEW;
    END IF;

    -- Self-update by nurse/doctor/chv: block all privilege/tenant columns
    IF OLD.user_id = auth.uid() THEN
        IF NEW.role IS DISTINCT FROM OLD.role
           OR NEW.facility_id IS DISTINCT FROM OLD.facility_id
           OR NEW.status IS DISTINCT FROM OLD.status
           OR NEW.user_id IS DISTINCT FROM OLD.user_id THEN
            RAISE EXCEPTION 'Staff cannot modify their own role, facility_id, status, or user_id';
        END IF;
        RETURN NEW;
    END IF;

    RAISE EXCEPTION 'Unauthorized nurse update';
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS trg_protect_nurses_sensitive_columns ON public.nurses;
CREATE TRIGGER trg_protect_nurses_sensitive_columns
    BEFORE INSERT OR UPDATE ON public.nurses
    FOR EACH ROW
    EXECUTE FUNCTION public.protect_nurses_sensitive_columns();


CREATE OR REPLACE FUNCTION public.protect_mothers_sensitive_columns()
RETURNS TRIGGER AS $$
DECLARE
    v_caller_role public.app_role;
BEGIN
    -- Always hash raw PINs so plaintext PINs never persist in mothers.pin_code
    IF NEW.pin_code IS NOT NULL AND NEW.pin_code <> '' AND NEW.pin_code !~ '^\$2[aby]\$' THEN
        NEW.pin_code := crypt(NEW.pin_code, gen_salt('bf'));
    END IF;

    IF auth.uid() IS NULL THEN
        RETURN NEW;
    END IF;

    v_caller_role := public.get_user_role();

    IF v_caller_role IN ('super_admin'::public.app_role, 'facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
        IF TG_OP = 'UPDATE' AND v_caller_role <> 'super_admin'::public.app_role THEN
            IF NEW.facility_id IS DISTINCT FROM OLD.facility_id THEN
                RAISE EXCEPTION 'Facility staff cannot reassign a mother to another facility';
            END IF;
            IF NEW.user_id IS DISTINCT FROM OLD.user_id AND OLD.user_id IS NOT NULL THEN
                RAISE EXCEPTION 'Cannot overwrite an already linked mother user_id';
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    -- Mother self-insert or self-update
    IF TG_OP = 'INSERT' THEN
        IF NEW.user_id IS DISTINCT FROM auth.uid() THEN
            RAISE EXCEPTION 'Cannot create mother profile for another user_id';
        END IF;
        NEW.risk_level := 'low';
        NEW.risk_score := 0;
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' AND OLD.user_id = auth.uid() THEN
        IF NEW.user_id IS DISTINCT FROM OLD.user_id
           OR NEW.facility_id IS DISTINCT FROM OLD.facility_id
           OR NEW.risk_level IS DISTINCT FROM OLD.risk_level
           OR NEW.risk_score IS DISTINCT FROM OLD.risk_score THEN
            RAISE EXCEPTION 'Mothers cannot modify user_id, facility_id, or clinical risk classification';
        END IF;
        RETURN NEW;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS trg_protect_mothers_sensitive_columns ON public.mothers;
CREATE TRIGGER trg_protect_mothers_sensitive_columns
    BEFORE INSERT OR UPDATE ON public.mothers
    FOR EACH ROW
    EXECUTE FUNCTION public.protect_mothers_sensitive_columns();


-- -------------------------------------------------------------------------
-- 3. HARDEN RLS POLICIES ACROSS ALL CLINICAL & ADMIN TABLES
-- -------------------------------------------------------------------------

-- A. FACILITIES: Remove user_metadata trust
DROP POLICY IF EXISTS "Super admin facilities write access" ON public.facilities;
CREATE POLICY "Super admin facilities write access"
    ON public.facilities FOR ALL TO authenticated
    USING (public.get_user_role() = 'super_admin'::public.app_role)
    WITH CHECK (public.get_user_role() = 'super_admin'::public.app_role);

-- B. NURSES: Remove user_metadata trust & add active status / WITH CHECK guards
DROP POLICY IF EXISTS "Allow super admins full access to nurses" ON public.nurses;
CREATE POLICY "Allow super admins full access to nurses"
    ON public.nurses FOR ALL TO authenticated
    USING (public.get_user_role() = 'super_admin'::public.app_role)
    WITH CHECK (public.get_user_role() = 'super_admin'::public.app_role);

DROP POLICY IF EXISTS "Allow facility admins to manage facility nurses" ON public.nurses;
CREATE POLICY "Allow facility admins to manage facility nurses"
    ON public.nurses FOR ALL TO authenticated
    USING (public.get_user_role() = 'facility_admin'::public.app_role AND facility_id = public.get_user_facility_id())
    WITH CHECK (public.get_user_role() = 'facility_admin'::public.app_role AND facility_id = public.get_user_facility_id());

DROP POLICY IF EXISTS "Allow nurses to view other nurses at same facility" ON public.nurses;
CREATE POLICY "Allow nurses to view other nurses at same facility"
    ON public.nurses FOR SELECT TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND facility_id = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "Allow nurses to update their own profile" ON public.nurses;
CREATE POLICY "Allow nurses to update their own profile"
    ON public.nurses FOR UPDATE TO authenticated
    USING (user_id = auth.uid() AND status = 'active')
    WITH CHECK (user_id = auth.uid() AND status = 'active');

-- C. TEMPORARY GRANTS: Proper WITH CHECK and admin scoping
DROP POLICY IF EXISTS "Allow super admins full access to temporary grants" ON public.temporary_grants;
CREATE POLICY "Allow super admins full access to temporary grants"
    ON public.temporary_grants FOR ALL TO authenticated
    USING (public.get_user_role() = 'super_admin'::public.app_role)
    WITH CHECK (public.get_user_role() = 'super_admin'::public.app_role);

-- D. MOTHERS: Self-signup INSERT + active county_admin + moh_admin read
DROP POLICY IF EXISTS "Mothers insert own profile" ON public.mothers;
CREATE POLICY "Mothers insert own profile"
    ON public.mothers FOR INSERT TO authenticated
    WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "County admins view mothers in county" ON public.mothers;
CREATE POLICY "County admins view mothers in county"
    ON public.mothers FOR SELECT TO authenticated
    USING (public.get_user_role() = 'county_admin'::public.app_role AND county = public.get_staff_county());

DROP POLICY IF EXISTS "MOH admins view mothers" ON public.mothers;
CREATE POLICY "MOH admins view mothers"
    ON public.mothers FOR SELECT TO authenticated
    USING (public.get_user_role() = 'moh_admin'::public.app_role);

-- E. CHILDREN: Add WITH CHECK on UPDATE, active county_admin, moh_admin read
DROP POLICY IF EXISTS "Facility staff update children" ON public.children;
CREATE POLICY "Facility staff update children"
    ON public.children FOR UPDATE TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = mother_id) = public.get_user_facility_id()
    )
    WITH CHECK (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = mother_id) = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "Mothers update own children" ON public.children;
CREATE POLICY "Mothers update own children"
    ON public.children FOR UPDATE TO authenticated
    USING ((SELECT user_id FROM public.mothers WHERE id = mother_id) = auth.uid())
    WITH CHECK ((SELECT user_id FROM public.mothers WHERE id = mother_id) = auth.uid());

DROP POLICY IF EXISTS "County admins view children in county" ON public.children;
CREATE POLICY "County admins view children in county"
    ON public.children FOR SELECT TO authenticated
    USING (
        public.get_user_role() = 'county_admin'::public.app_role
        AND (SELECT county FROM public.mothers WHERE id = mother_id) = public.get_staff_county()
    );

DROP POLICY IF EXISTS "MOH admins view children" ON public.children;
CREATE POLICY "MOH admins view children"
    ON public.children FOR SELECT TO authenticated
    USING (public.get_user_role() = 'moh_admin'::public.app_role);

-- F. ANC VISITS: Add WITH CHECK on UPDATE, active county_admin, moh_admin read
DROP POLICY IF EXISTS "Facility staff update visits" ON public.anc_visits;
CREATE POLICY "Facility staff update visits"
    ON public.anc_visits FOR UPDATE TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = mother_id) = public.get_user_facility_id()
    )
    WITH CHECK (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = mother_id) = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "County admins view visits in county" ON public.anc_visits;
CREATE POLICY "County admins view visits in county"
    ON public.anc_visits FOR SELECT TO authenticated
    USING (
        public.get_user_role() = 'county_admin'::public.app_role
        AND (SELECT county FROM public.mothers WHERE id = mother_id) = public.get_staff_county()
    );

DROP POLICY IF EXISTS "MOH admins view visits" ON public.anc_visits;
CREATE POLICY "MOH admins view visits"
    ON public.anc_visits FOR SELECT TO authenticated
    USING (public.get_user_role() = 'moh_admin'::public.app_role);

-- G. GROWTH RECORDS: Add WITH CHECK on UPDATE, active county_admin, moh_admin read
DROP POLICY IF EXISTS "Facility staff update growth records" ON public.growth_records;
CREATE POLICY "Facility staff update growth records"
    ON public.growth_records FOR UPDATE TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_user_facility_id()
    )
    WITH CHECK (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "County admins view growth records in county" ON public.growth_records;
CREATE POLICY "County admins view growth records in county"
    ON public.growth_records FOR SELECT TO authenticated
    USING (
        public.get_user_role() = 'county_admin'::public.app_role
        AND (SELECT county FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_staff_county()
    );

DROP POLICY IF EXISTS "MOH admins view growth records" ON public.growth_records;
CREATE POLICY "MOH admins view growth records"
    ON public.growth_records FOR SELECT TO authenticated
    USING (public.get_user_role() = 'moh_admin'::public.app_role);

-- H. IMMUNIZATIONS: Add WITH CHECK on UPDATE, active county_admin, moh_admin read
DROP POLICY IF EXISTS "Facility staff update immunizations" ON public.immunizations;
CREATE POLICY "Facility staff update immunizations"
    ON public.immunizations FOR UPDATE TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_user_facility_id()
    )
    WITH CHECK (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "County admins view immunizations in county" ON public.immunizations;
CREATE POLICY "County admins view immunizations in county"
    ON public.immunizations FOR SELECT TO authenticated
    USING (
        public.get_user_role() = 'county_admin'::public.app_role
        AND (SELECT county FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_staff_county()
    );

DROP POLICY IF EXISTS "MOH admins view immunizations" ON public.immunizations;
CREATE POLICY "MOH admins view immunizations"
    ON public.immunizations FOR SELECT TO authenticated
    USING (public.get_user_role() = 'moh_admin'::public.app_role);

-- I. MILESTONES: Add WITH CHECK on UPDATE, active county_admin, moh_admin read
DROP POLICY IF EXISTS "Facility staff update milestones" ON public.milestones;
CREATE POLICY "Facility staff update milestones"
    ON public.milestones FOR UPDATE TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_user_facility_id()
    )
    WITH CHECK (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "County admins view milestones in county" ON public.milestones;
CREATE POLICY "County admins view milestones in county"
    ON public.milestones FOR SELECT TO authenticated
    USING (
        public.get_user_role() = 'county_admin'::public.app_role
        AND (SELECT county FROM public.mothers WHERE id = (SELECT mother_id FROM public.children WHERE id = child_id)) = public.get_staff_county()
    );

DROP POLICY IF EXISTS "MOH admins view milestones" ON public.milestones;
CREATE POLICY "MOH admins view milestones"
    ON public.milestones FOR SELECT TO authenticated
    USING (public.get_user_role() = 'moh_admin'::public.app_role);

-- J. AI ALERTS: Replace FOR ALL with explicit SELECT/INSERT/UPDATE (no DELETE), add WITH CHECK
DROP POLICY IF EXISTS "Facility staff manage alerts" ON public.ai_alerts;
DROP POLICY IF EXISTS "Facility staff select alerts" ON public.ai_alerts;
CREATE POLICY "Facility staff select alerts"
    ON public.ai_alerts FOR SELECT TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = mother_id) = public.get_user_facility_id()
    );
DROP POLICY IF EXISTS "Facility staff insert alerts" ON public.ai_alerts;
CREATE POLICY "Facility staff insert alerts"
    ON public.ai_alerts FOR INSERT TO authenticated
    WITH CHECK (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = mother_id) = public.get_user_facility_id()
    );
DROP POLICY IF EXISTS "Facility staff update alerts" ON public.ai_alerts;
CREATE POLICY "Facility staff update alerts"
    ON public.ai_alerts FOR UPDATE TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = mother_id) = public.get_user_facility_id()
    )
    WITH CHECK (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND (SELECT facility_id FROM public.mothers WHERE id = mother_id) = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "County admins view alerts in county" ON public.ai_alerts;
CREATE POLICY "County admins view alerts in county"
    ON public.ai_alerts FOR SELECT TO authenticated
    USING (
        public.get_user_role() = 'county_admin'::public.app_role
        AND (SELECT county FROM public.mothers WHERE id = mother_id) = public.get_staff_county()
    );

DROP POLICY IF EXISTS "MOH admins view alerts" ON public.ai_alerts;
CREATE POLICY "MOH admins view alerts"
    ON public.ai_alerts FOR SELECT TO authenticated
    USING (public.get_user_role() = 'moh_admin'::public.app_role);

DROP POLICY IF EXISTS "Mothers view own alerts" ON public.ai_alerts;
DROP POLICY IF EXISTS "Mothers select own alerts" ON public.ai_alerts;
CREATE POLICY "Mothers select own alerts"
    ON public.ai_alerts FOR SELECT TO authenticated
    USING (mother_id = (SELECT id FROM public.mothers WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS "Mothers insert own alerts" ON public.ai_alerts;
CREATE POLICY "Mothers insert own alerts"
    ON public.ai_alerts FOR INSERT TO authenticated
    WITH CHECK (mother_id = (SELECT id FROM public.mothers WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS "Mothers update own alerts" ON public.ai_alerts;
CREATE POLICY "Mothers update own alerts"
    ON public.ai_alerts FOR UPDATE TO authenticated
    USING (mother_id = (SELECT id FROM public.mothers WHERE user_id = auth.uid()))
    WITH CHECK (mother_id = (SELECT id FROM public.mothers WHERE user_id = auth.uid()));

-- K. DEVELOPER CONCERNS: Require active staff role (mothers must not read/write facility concerns)
DROP POLICY IF EXISTS "Allow facility staff to manage facility concerns" ON public.developer_concerns;
CREATE POLICY "Allow facility staff to manage facility concerns"
    ON public.developer_concerns FOR ALL TO authenticated
    USING (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND facility_id = public.get_user_facility_id()
    )
    WITH CHECK (
        public.get_user_role() IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role)
        AND facility_id = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "Allow super admins full access to concerns" ON public.developer_concerns;
CREATE POLICY "Allow super admins full access to concerns"
    ON public.developer_concerns FOR ALL TO authenticated
    USING (public.get_user_role() = 'super_admin'::public.app_role)
    WITH CHECK (public.get_user_role() = 'super_admin'::public.app_role);

-- L. APPLIED MUTATIONS: Tenant-isolated SELECT (own mutations or super_admin only)
DROP POLICY IF EXISTS "Authenticated users can view applied mutations" ON public.applied_mutations;
DROP POLICY IF EXISTS "Users view own applied mutations" ON public.applied_mutations;
CREATE POLICY "Users view own applied mutations"
    ON public.applied_mutations FOR SELECT TO authenticated
    USING (
        applied_by = auth.uid()
        OR public.get_user_role() = 'super_admin'::public.app_role
    );

DROP POLICY IF EXISTS "System can insert applied mutations" ON public.applied_mutations;
DROP POLICY IF EXISTS "Users insert own applied mutations" ON public.applied_mutations;
CREATE POLICY "Users insert own applied mutations"
    ON public.applied_mutations FOR INSERT TO authenticated
    WITH CHECK (auth.uid() IS NOT NULL AND applied_by = auth.uid());


-- -------------------------------------------------------------------------
-- 4. AUDIT LOGS RLS & SERVER-SIDE CLINICAL AUDIT TRIGGERS
-- -------------------------------------------------------------------------

ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Super and MOH admins read all audit logs" ON public.audit_logs;
CREATE POLICY "Super and MOH admins read all audit logs"
    ON public.audit_logs FOR SELECT TO authenticated
    USING (public.get_user_role() IN ('super_admin'::public.app_role, 'moh_admin'::public.app_role));

DROP POLICY IF EXISTS "County admins read county audit logs" ON public.audit_logs;
CREATE POLICY "County admins read county audit logs"
    ON public.audit_logs FOR SELECT TO authenticated
    USING (
        public.get_user_role() = 'county_admin'::public.app_role
        AND facility_id IN (SELECT id FROM public.facilities WHERE county = public.get_staff_county())
    );

DROP POLICY IF EXISTS "Facility admins read facility audit logs" ON public.audit_logs;
CREATE POLICY "Facility admins read facility audit logs"
    ON public.audit_logs FOR SELECT TO authenticated
    USING (
        public.get_user_role() = 'facility_admin'::public.app_role
        AND facility_id = public.get_user_facility_id()
    );

DROP POLICY IF EXISTS "Deny direct audit log inserts from clients" ON public.audit_logs;
CREATE POLICY "Deny direct audit log inserts from clients"
    ON public.audit_logs FOR INSERT TO authenticated, anon
    WITH CHECK (false);

CREATE OR REPLACE FUNCTION public.log_clinical_audit_event()
RETURNS TRIGGER AS $$
DECLARE
    v_actor_id UUID;
    v_actor_role TEXT;
    v_facility_id UUID;
    v_record_id UUID;
    v_old JSONB;
    v_new JSONB;
BEGIN
    v_actor_id := auth.uid();
    v_actor_role := COALESCE(public.get_user_role()::TEXT, 'system');
    v_facility_id := public.get_user_facility_id();

    IF TG_OP = 'DELETE' THEN
        v_record_id := OLD.id;
        v_old := to_jsonb(OLD) - 'pin_code' - 'activation_code';
        v_new := NULL;
    ELSIF TG_OP = 'INSERT' THEN
        v_record_id := NEW.id;
        v_old := NULL;
        v_new := to_jsonb(NEW) - 'pin_code' - 'activation_code';
    ELSE
        v_record_id := NEW.id;
        v_old := to_jsonb(OLD) - 'pin_code' - 'activation_code';
        v_new := to_jsonb(NEW) - 'pin_code' - 'activation_code';
    END IF;

    -- Derive facility_id from record when actor is system/mother without facility context
    IF v_facility_id IS NULL THEN
        IF TG_TABLE_NAME IN ('mothers', 'nurses', 'developer_concerns') THEN
            v_facility_id := COALESCE((v_new ->> 'facility_id')::UUID, (v_old ->> 'facility_id')::UUID);
        ELSIF TG_TABLE_NAME IN ('children', 'anc_visits', 'ai_alerts') THEN
            SELECT facility_id INTO v_facility_id
            FROM public.mothers
            WHERE id = COALESCE((v_new ->> 'mother_id')::UUID, (v_old ->> 'mother_id')::UUID);
        ELSIF TG_TABLE_NAME IN ('growth_records', 'immunizations', 'milestones') THEN
            SELECT m.facility_id INTO v_facility_id
            FROM public.children c
            JOIN public.mothers m ON m.id = c.mother_id
            WHERE c.id = COALESCE((v_new ->> 'child_id')::UUID, (v_old ->> 'child_id')::UUID);
        END IF;
    END IF;

    INSERT INTO public.audit_logs (
        operator_id,
        operator_role,
        facility_id,
        action,
        affected_record_id,
        old_value,
        new_value
    ) VALUES (
        v_actor_id,
        v_actor_role,
        v_facility_id,
        UPPER(TG_TABLE_NAME) || '_' || TG_OP,
        v_record_id,
        v_old,
        v_new
    );

    RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS trg_audit_mothers ON public.mothers;
CREATE TRIGGER trg_audit_mothers
    AFTER INSERT OR UPDATE OR DELETE ON public.mothers
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();

DROP TRIGGER IF EXISTS trg_audit_children ON public.children;
CREATE TRIGGER trg_audit_children
    AFTER INSERT OR UPDATE OR DELETE ON public.children
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();

DROP TRIGGER IF EXISTS trg_audit_anc_visits ON public.anc_visits;
CREATE TRIGGER trg_audit_anc_visits
    AFTER INSERT OR UPDATE OR DELETE ON public.anc_visits
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();

DROP TRIGGER IF EXISTS trg_audit_growth_records ON public.growth_records;
CREATE TRIGGER trg_audit_growth_records
    AFTER INSERT OR UPDATE OR DELETE ON public.growth_records
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();

DROP TRIGGER IF EXISTS trg_audit_immunizations ON public.immunizations;
CREATE TRIGGER trg_audit_immunizations
    AFTER INSERT OR UPDATE OR DELETE ON public.immunizations
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();

DROP TRIGGER IF EXISTS trg_audit_ai_alerts ON public.ai_alerts;
CREATE TRIGGER trg_audit_ai_alerts
    AFTER INSERT OR UPDATE OR DELETE ON public.ai_alerts
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();

DROP TRIGGER IF EXISTS trg_audit_nurses ON public.nurses;
CREATE TRIGGER trg_audit_nurses
    AFTER INSERT OR UPDATE OR DELETE ON public.nurses
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();


-- -------------------------------------------------------------------------
-- 5. HARDEN apply_offline_mutations() (SECURITY INVOKER + EXPLICIT AUTHZ)
-- -------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.apply_offline_mutations(mutations JSONB)
RETURNS JSONB AS $$
DECLARE
    v_item JSONB;
    v_mutation_id UUID;
    v_table TEXT;
    v_record_id UUID;
    v_action TEXT;
    v_payload JSONB;
    v_role public.app_role;
    v_facility_id UUID;
    v_mother_id UUID;
    v_child_id UUID;
    v_processed_count INT := 0;
    v_skipped_count INT := 0;
    v_error_count INT := 0;
    v_errors JSONB := '[]'::JSONB;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    v_role := public.get_user_role();
    v_facility_id := public.get_user_facility_id();

    IF v_role IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: caller has no active role';
    END IF;

    IF jsonb_typeof(mutations) <> 'array' THEN
        RAISE EXCEPTION 'Invalid mutations format: Expected JSON array';
    END IF;

    FOR v_item IN SELECT * FROM jsonb_array_elements(mutations)
    LOOP
        BEGIN
            v_mutation_id := (v_item ->> 'client_mutation_id')::UUID;
            v_table := v_item ->> 'table';
            v_record_id := NULLIF(v_item ->> 'record_id', '')::UUID;
            v_action := LOWER(COALESCE(v_item ->> 'action', ''));
            v_payload := COALESCE(v_item -> 'payload', '{}'::JSONB);

            IF v_mutation_id IS NULL THEN
                RAISE EXCEPTION 'client_mutation_id is required';
            END IF;

            IF v_action NOT IN ('create', 'update') THEN
                RAISE EXCEPTION 'Action % not permitted for offline mutation outbox', v_action;
            END IF;

            -- 1. Idempotency Check (scoped to caller's applied_mutations via RLS)
            IF EXISTS (SELECT 1 FROM public.applied_mutations WHERE client_mutation_id = v_mutation_id) THEN
                v_skipped_count := v_skipped_count + 1;
                CONTINUE;
            END IF;

            -- 2. Explicit Allowlisted Table & Role/Ownership Dispatch (RLS also enforced via SECURITY INVOKER)
            IF v_table = 'mothers' THEN
                IF v_action = 'create' THEN
                    IF v_role IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
                        IF v_facility_id IS NULL THEN
                            RAISE EXCEPTION 'Staff caller has no active facility_id';
                        END IF;
                        v_record_id := COALESCE(v_record_id, NULLIF(v_payload ->> 'id', '')::UUID, gen_random_uuid());
                        INSERT INTO public.mothers (
                            id, facility_id, user_id, full_name, phone, county,
                            national_id, anc_number, pregnancy_status, edd, lmp,
                            gravida, parity, profile_complete
                        ) VALUES (
                            v_record_id,
                            v_facility_id,
                            NULL,
                            v_payload ->> 'full_name',
                            v_payload ->> 'phone',
                            v_payload ->> 'county',
                            v_payload ->> 'national_id',
                            v_payload ->> 'anc_number',
                            COALESCE(v_payload ->> 'pregnancy_status', 'pregnant'),
                            NULLIF(v_payload ->> 'edd', '')::DATE,
                            NULLIF(v_payload ->> 'lmp', '')::DATE,
                            NULLIF(v_payload ->> 'gravida', '')::INT,
                            NULLIF(v_payload ->> 'parity', '')::INT,
                            COALESCE((v_payload ->> 'profile_complete')::BOOLEAN, FALSE)
                        );
                    ELSE
                        RAISE EXCEPTION 'Role % cannot create mother records via outbox', v_role;
                    END IF;
                ELSIF v_action = 'update' THEN
                    IF v_record_id IS NULL THEN
                        RAISE EXCEPTION 'record_id is required for update';
                    END IF;
                    IF v_role = 'mother'::public.app_role THEN
                        UPDATE public.mothers SET
                            phone = COALESCE(v_payload ->> 'phone', phone),
                            county = COALESCE(v_payload ->> 'county', county),
                            pregnancy_status = COALESCE(v_payload ->> 'pregnancy_status', pregnancy_status),
                            updated_at = NOW()
                        WHERE id = v_record_id AND user_id = auth.uid();
                    ELSIF v_role IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
                        UPDATE public.mothers SET
                            phone = COALESCE(v_payload ->> 'phone', phone),
                            risk_level = COALESCE(v_payload ->> 'risk_level', risk_level),
                            pregnancy_status = COALESCE(v_payload ->> 'pregnancy_status', pregnancy_status),
                            updated_at = NOW()
                        WHERE id = v_record_id AND facility_id = v_facility_id;
                    ELSE
                        RAISE EXCEPTION 'Role % cannot update mothers', v_role;
                    END IF;
                    IF NOT FOUND THEN
                        RAISE EXCEPTION 'Mother record not found or access denied';
                    END IF;
                END IF;

            ELSIF v_table = 'children' THEN
                IF v_action = 'create' THEN
                    v_mother_id := NULLIF(v_payload ->> 'mother_id', '')::UUID;
                    IF v_mother_id IS NULL THEN
                        RAISE EXCEPTION 'mother_id is required';
                    END IF;
                    IF v_role = 'mother'::public.app_role THEN
                        IF NOT EXISTS (SELECT 1 FROM public.mothers WHERE id = v_mother_id AND user_id = auth.uid()) THEN
                            RAISE EXCEPTION 'Mother does not own target mother_id';
                        END IF;
                    ELSIF v_role IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
                        IF NOT EXISTS (SELECT 1 FROM public.mothers WHERE id = v_mother_id AND facility_id = v_facility_id) THEN
                            RAISE EXCEPTION 'Target mother_id is outside caller facility';
                        END IF;
                    ELSE
                        RAISE EXCEPTION 'Role % cannot create children', v_role;
                    END IF;
                    v_record_id := COALESCE(v_record_id, NULLIF(v_payload ->> 'id', '')::UUID, gen_random_uuid());
                    INSERT INTO public.children (
                        id, mother_id, full_name, date_of_birth, gender, birth_weight_kg, health_status
                    ) VALUES (
                        v_record_id,
                        v_mother_id,
                        v_payload ->> 'full_name',
                        (v_payload ->> 'date_of_birth')::DATE,
                        v_payload ->> 'gender',
                        NULLIF(v_payload ->> 'birth_weight_kg', '')::NUMERIC,
                        COALESCE(v_payload ->> 'health_status', 'healthy')
                    );
                ELSIF v_action = 'update' THEN
                    IF v_record_id IS NULL THEN
                        RAISE EXCEPTION 'record_id is required for update';
                    END IF;
                    IF v_role = 'mother'::public.app_role THEN
                        UPDATE public.children SET
                            full_name = COALESCE(v_payload ->> 'full_name', full_name),
                            updated_at = NOW()
                        WHERE id = v_record_id
                          AND mother_id IN (SELECT id FROM public.mothers WHERE user_id = auth.uid());
                    ELSIF v_role IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
                        UPDATE public.children SET
                            health_status = COALESCE(v_payload ->> 'health_status', health_status),
                            updated_at = NOW()
                        WHERE id = v_record_id
                          AND mother_id IN (SELECT id FROM public.mothers WHERE facility_id = v_facility_id);
                    ELSE
                        RAISE EXCEPTION 'Role % cannot update children', v_role;
                    END IF;
                    IF NOT FOUND THEN
                        RAISE EXCEPTION 'Child record not found or access denied';
                    END IF;
                END IF;

            ELSIF v_table = 'anc_visits' THEN
                IF v_role NOT IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role) THEN
                    RAISE EXCEPTION 'Role % cannot mutate anc_visits', v_role;
                END IF;
                IF v_action = 'create' THEN
                    v_mother_id := NULLIF(v_payload ->> 'mother_id', '')::UUID;
                    IF NOT EXISTS (SELECT 1 FROM public.mothers WHERE id = v_mother_id AND facility_id = v_facility_id) THEN
                        RAISE EXCEPTION 'Target mother_id is outside caller facility';
                    END IF;
                    v_record_id := COALESCE(v_record_id, NULLIF(v_payload ->> 'id', '')::UUID, gen_random_uuid());
                    INSERT INTO public.anc_visits (
                        id, mother_id, visit_date, visit_number, gestational_age_weeks,
                        weight_kg, blood_pressure_systolic, blood_pressure_diastolic,
                        haemoglobin, notes, next_visit_date, clinician_name
                    ) VALUES (
                        v_record_id,
                        v_mother_id,
                        (v_payload ->> 'visit_date')::DATE,
                        NULLIF(v_payload ->> 'visit_number', '')::NUMERIC,
                        NULLIF(v_payload ->> 'gestational_age_weeks', '')::NUMERIC,
                        NULLIF(v_payload ->> 'weight_kg', '')::NUMERIC,
                        NULLIF(v_payload ->> 'blood_pressure_systolic', '')::NUMERIC,
                        NULLIF(v_payload ->> 'blood_pressure_diastolic', '')::NUMERIC,
                        NULLIF(v_payload ->> 'haemoglobin', '')::NUMERIC,
                        v_payload ->> 'notes',
                        NULLIF(v_payload ->> 'next_visit_date', '')::DATE,
                        v_payload ->> 'clinician_name'
                    );
                ELSIF v_action = 'update' THEN
                    UPDATE public.anc_visits SET
                        notes = COALESCE(v_payload ->> 'notes', notes),
                        updated_at = NOW()
                    WHERE id = v_record_id
                      AND mother_id IN (SELECT id FROM public.mothers WHERE facility_id = v_facility_id);
                    IF NOT FOUND THEN
                        RAISE EXCEPTION 'ANC visit not found or access denied';
                    END IF;
                END IF;

            ELSIF v_table = 'growth_records' THEN
                IF v_role NOT IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
                    RAISE EXCEPTION 'Role % cannot mutate growth_records', v_role;
                END IF;
                IF v_action = 'create' THEN
                    v_child_id := NULLIF(v_payload ->> 'child_id', '')::UUID;
                    IF NOT EXISTS (
                        SELECT 1 FROM public.children c
                        JOIN public.mothers m ON m.id = c.mother_id
                        WHERE c.id = v_child_id AND m.facility_id = v_facility_id
                    ) THEN
                        RAISE EXCEPTION 'Target child_id is outside caller facility';
                    END IF;
                    v_record_id := COALESCE(v_record_id, NULLIF(v_payload ->> 'id', '')::UUID, gen_random_uuid());
                    INSERT INTO public.growth_records (
                        id, child_id, recorded_date, age_months, weight_kg, height_cm,
                        muac_cm, head_circumference_cm, weight_for_age_zscore, nutrition_status, recorded_by
                    ) VALUES (
                        v_record_id,
                        v_child_id,
                        (v_payload ->> 'recorded_date')::DATE,
                        NULLIF(v_payload ->> 'age_months', '')::INT,
                        NULLIF(v_payload ->> 'weight_kg', '')::NUMERIC,
                        NULLIF(v_payload ->> 'height_cm', '')::NUMERIC,
                        NULLIF(v_payload ->> 'muac_cm', '')::NUMERIC,
                        NULLIF(v_payload ->> 'head_circumference_cm', '')::NUMERIC,
                        NULLIF(v_payload ->> 'weight_for_age_zscore', '')::NUMERIC,
                        v_payload ->> 'nutrition_status',
                        v_payload ->> 'recorded_by'
                    );
                ELSE
                    RAISE EXCEPTION 'Action % not permitted on growth_records', v_action;
                END IF;

            ELSIF v_table = 'immunizations' THEN
                IF v_role NOT IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role) THEN
                    RAISE EXCEPTION 'Role % cannot mutate immunizations', v_role;
                END IF;
                IF v_action = 'create' THEN
                    v_child_id := NULLIF(v_payload ->> 'child_id', '')::UUID;
                    IF NOT EXISTS (
                        SELECT 1 FROM public.children c
                        JOIN public.mothers m ON m.id = c.mother_id
                        WHERE c.id = v_child_id AND m.facility_id = v_facility_id
                    ) THEN
                        RAISE EXCEPTION 'Target child_id is outside caller facility';
                    END IF;
                    v_record_id := COALESCE(v_record_id, NULLIF(v_payload ->> 'id', '')::UUID, gen_random_uuid());
                    INSERT INTO public.immunizations (
                        id, child_id, vaccine_name, dose_number, scheduled_date,
                        given_date, status, batch_number, administered_by
                    ) VALUES (
                        v_record_id,
                        v_child_id,
                        v_payload ->> 'vaccine_name',
                        NULLIF(v_payload ->> 'dose_number', '')::INT,
                        NULLIF(v_payload ->> 'scheduled_date', '')::DATE,
                        NULLIF(v_payload ->> 'given_date', '')::DATE,
                        COALESCE(v_payload ->> 'status', 'scheduled'),
                        v_payload ->> 'batch_number',
                        v_payload ->> 'administered_by'
                    );
                ELSIF v_action = 'update' THEN
                    UPDATE public.immunizations SET
                        status = COALESCE(v_payload ->> 'status', status),
                        given_date = COALESCE(NULLIF(v_payload ->> 'given_date', '')::DATE, given_date),
                        batch_number = COALESCE(v_payload ->> 'batch_number', batch_number),
                        administered_by = COALESCE(v_payload ->> 'administered_by', administered_by),
                        updated_at = NOW()
                    WHERE id = v_record_id
                      AND child_id IN (
                          SELECT c.id FROM public.children c
                          JOIN public.mothers m ON m.id = c.mother_id
                          WHERE m.facility_id = v_facility_id
                      );
                    IF NOT FOUND THEN
                        RAISE EXCEPTION 'Immunization record not found or access denied';
                    END IF;
                END IF;

            ELSIF v_table = 'milestones' THEN
                IF v_role NOT IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
                    RAISE EXCEPTION 'Role % cannot mutate milestones', v_role;
                END IF;
                IF v_action = 'create' THEN
                    v_child_id := NULLIF(v_payload ->> 'child_id', '')::UUID;
                    IF NOT EXISTS (
                        SELECT 1 FROM public.children c
                        JOIN public.mothers m ON m.id = c.mother_id
                        WHERE c.id = v_child_id AND m.facility_id = v_facility_id
                    ) THEN
                        RAISE EXCEPTION 'Target child_id is outside caller facility';
                    END IF;
                    v_record_id := COALESCE(v_record_id, NULLIF(v_payload ->> 'id', '')::UUID, gen_random_uuid());
                    INSERT INTO public.milestones (
                        id, child_id, milestone_name, category, expected_age_months, achieved_date, status, notes
                    ) VALUES (
                        v_record_id,
                        v_child_id,
                        v_payload ->> 'milestone_name',
                        v_payload ->> 'category',
                        NULLIF(v_payload ->> 'expected_age_months', '')::NUMERIC,
                        NULLIF(v_payload ->> 'achieved_date', '')::DATE,
                        COALESCE(v_payload ->> 'status', 'upcoming'),
                        v_payload ->> 'notes'
                    );
                ELSIF v_action = 'update' THEN
                    UPDATE public.milestones SET
                        status = COALESCE(v_payload ->> 'status', status),
                        achieved_date = COALESCE(NULLIF(v_payload ->> 'achieved_date', '')::DATE, achieved_date),
                        updated_at = NOW()
                    WHERE id = v_record_id
                      AND child_id IN (
                          SELECT c.id FROM public.children c
                          JOIN public.mothers m ON m.id = c.mother_id
                          WHERE m.facility_id = v_facility_id
                      );
                    IF NOT FOUND THEN
                        RAISE EXCEPTION 'Milestone record not found or access denied';
                    END IF;
                END IF;

            ELSIF v_table = 'ai_alerts' THEN
                IF v_action = 'create' THEN
                    v_mother_id := NULLIF(v_payload ->> 'mother_id', '')::UUID;
                    IF v_role = 'mother'::public.app_role THEN
                        IF NOT EXISTS (SELECT 1 FROM public.mothers WHERE id = v_mother_id AND user_id = auth.uid()) THEN
                            RAISE EXCEPTION 'Mother does not own target mother_id';
                        END IF;
                    ELSIF v_role IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
                        IF NOT EXISTS (SELECT 1 FROM public.mothers WHERE id = v_mother_id AND facility_id = v_facility_id) THEN
                            RAISE EXCEPTION 'Target mother_id is outside caller facility';
                        END IF;
                    ELSE
                        RAISE EXCEPTION 'Role % cannot create ai_alerts', v_role;
                    END IF;
                    v_record_id := COALESCE(v_record_id, NULLIF(v_payload ->> 'id', '')::UUID, gen_random_uuid());
                    INSERT INTO public.ai_alerts (
                        id, mother_id, child_id, alert_type, severity, title, message,
                        action_label, is_read, is_resolved
                    ) VALUES (
                        v_record_id,
                        v_mother_id,
                        NULLIF(v_payload ->> 'child_id', '')::UUID,
                        v_payload ->> 'alert_type',
                        COALESCE(v_payload ->> 'severity', 'info'),
                        v_payload ->> 'title',
                        v_payload ->> 'message',
                        v_payload ->> 'action_label',
                        COALESCE((v_payload ->> 'is_read')::BOOLEAN, FALSE),
                        COALESCE((v_payload ->> 'is_resolved')::BOOLEAN, FALSE)
                    );
                ELSIF v_action = 'update' THEN
                    IF v_role = 'mother'::public.app_role THEN
                        UPDATE public.ai_alerts SET
                            is_read = COALESCE((v_payload ->> 'is_read')::BOOLEAN, is_read),
                            updated_at = NOW()
                        WHERE id = v_record_id
                          AND mother_id IN (SELECT id FROM public.mothers WHERE user_id = auth.uid());
                    ELSIF v_role IN ('facility_admin'::public.app_role, 'nurse'::public.app_role, 'doctor'::public.app_role, 'chv'::public.app_role) THEN
                        UPDATE public.ai_alerts SET
                            is_read = COALESCE((v_payload ->> 'is_read')::BOOLEAN, is_read),
                            is_resolved = COALESCE((v_payload ->> 'is_resolved')::BOOLEAN, is_resolved),
                            updated_at = NOW()
                        WHERE id = v_record_id
                          AND mother_id IN (SELECT id FROM public.mothers WHERE facility_id = v_facility_id);
                    ELSE
                        RAISE EXCEPTION 'Role % cannot update ai_alerts', v_role;
                    END IF;
                    IF NOT FOUND THEN
                        RAISE EXCEPTION 'AI alert not found or access denied';
                    END IF;
                END IF;

            ELSE
                RAISE EXCEPTION 'Table % not permitted for offline mutation outbox', v_table;
            END IF;

            -- 3. Record Successful Mutation (enforced by RLS: applied_by = auth.uid())
            INSERT INTO public.applied_mutations (client_mutation_id, table_name, record_id, action, applied_by)
            VALUES (v_mutation_id, v_table, v_record_id, v_action, auth.uid());

            v_processed_count := v_processed_count + 1;

        EXCEPTION WHEN OTHERS THEN
            v_error_count := v_error_count + 1;
            v_errors := v_errors || jsonb_build_object(
                'client_mutation_id', v_mutation_id,
                'table', v_table,
                'error', SQLERRM
            );
        END;
    END LOOP;

    RETURN jsonb_build_object(
        'success', v_error_count = 0,
        'processed_count', v_processed_count,
        'skipped_count', v_skipped_count,
        'error_count', v_error_count,
        'errors', v_errors,
        'timestamp', NOW()
    );
END;
$$ LANGUAGE plpgsql SECURITY INVOKER SET search_path = public;

REVOKE ALL ON FUNCTION public.apply_offline_mutations(JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_offline_mutations(JSONB) TO authenticated;


-- -------------------------------------------------------------------------
-- 6. HARDEN REMAINING SECURITY DEFINER FUNCTIONS
-- -------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.request_emergency_access(p_record_id UUID, p_reason TEXT)
RETURNS VOID AS $$
DECLARE
    v_role TEXT;
    v_facility_id UUID;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    IF p_record_id IS NULL OR NULLIF(TRIM(p_reason), '') IS NULL THEN
        RAISE EXCEPTION 'Valid record_id and non-empty reason are required';
    END IF;

    v_role := public.get_user_role()::TEXT;
    v_facility_id := public.get_user_facility_id();

    IF v_role IS NULL OR v_role NOT IN ('super_admin', 'facility_admin', 'county_admin', 'moh_admin') THEN
        RAISE EXCEPTION 'Only active administrators can request emergency break-glass access';
    END IF;

    IF v_role = 'facility_admin' THEN
        IF NOT EXISTS (SELECT 1 FROM public.mothers WHERE id = p_record_id AND facility_id = v_facility_id) THEN
            RAISE EXCEPTION 'Facility admin cannot request break-glass access for records outside their facility';
        END IF;
    END IF;

    INSERT INTO public.audit_logs (operator_id, operator_role, facility_id, action, affected_record_id, new_value)
    VALUES (auth.uid(), v_role, v_facility_id, 'BREAK_GLASS_ACCESS_REQUESTED', p_record_id, jsonb_build_object('reason', TRIM(p_reason)));

    INSERT INTO public.temporary_grants (user_id, record_id, expires_at, reason)
    VALUES (auth.uid(), p_record_id, NOW() + INTERVAL '1 hour', TRIM(p_reason));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

REVOKE ALL ON FUNCTION public.request_emergency_access(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.request_emergency_access(UUID, TEXT) TO authenticated;


CREATE OR REPLACE FUNCTION public.verify_and_activate_mother(
    p_identifier TEXT,
    p_activation_code TEXT,
    p_user_id UUID,
    p_pin_code TEXT
)
RETURNS BOOLEAN AS $$
DECLARE
    v_caller_uid UUID;
    v_mother_id UUID;
    v_db_code TEXT;
    v_db_expiry TIMESTAMPTZ;
    v_hashed_input TEXT;
BEGIN
    v_caller_uid := auth.uid();
    IF v_caller_uid IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    -- Prevent arbitrary p_user_id binding (account takeover vector)
    IF p_user_id IS NOT NULL AND p_user_id <> v_caller_uid THEN
        RAISE EXCEPTION 'Cannot activate a mother profile for another user_id';
    END IF;

    IF NULLIF(TRIM(p_identifier), '') IS NULL OR NULLIF(TRIM(p_activation_code), '') IS NULL THEN
        RAISE EXCEPTION 'Identifier and activation code are required';
    END IF;

    SELECT id, activation_code, activation_expires_at
    INTO v_mother_id, v_db_code, v_db_expiry
    FROM public.mothers
    WHERE (replace(lower(national_id), ' ', '') = replace(lower(p_identifier), ' ', '')
       OR replace(lower(anc_number), ' ', '') = replace(lower(p_identifier), ' ', ''))
      AND user_id IS NULL
    LIMIT 1;

    IF v_mother_id IS NULL THEN
        IF EXISTS (
            SELECT 1 FROM public.mothers
            WHERE (replace(lower(national_id), ' ', '') = replace(lower(p_identifier), ' ', '')
               OR replace(lower(anc_number), ' ', '') = replace(lower(p_identifier), ' ', ''))
              AND user_id IS NOT NULL
        ) THEN
            RAISE EXCEPTION 'Profile is already activated. Please sign in directly.';
        ELSE
            RAISE EXCEPTION 'Profile record not found. Please contact your health facility.';
        END IF;
    END IF;

    IF v_db_expiry IS NOT NULL AND v_db_expiry < NOW() THEN
        RAISE EXCEPTION 'Activation code has expired. Please request a new one at the facility.';
    END IF;

    v_hashed_input := encode(digest(TRIM(p_activation_code), 'sha256'), 'hex');
    IF v_db_code IS NULL OR (v_db_code <> p_activation_code AND v_db_code <> v_hashed_input) THEN
        RAISE EXCEPTION 'Invalid activation code.';
    END IF;

    UPDATE public.mothers
    SET user_id = v_caller_uid,
        pin_code = CASE
            WHEN NULLIF(TRIM(p_pin_code), '') IS NOT NULL THEN crypt(p_pin_code, gen_salt('bf'))
            ELSE NULL
        END,
        profile_complete = TRUE,
        activation_code = NULL,
        activation_expires_at = NULL,
        updated_at = NOW()
    WHERE id = v_mother_id AND user_id IS NULL;

    RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

REVOKE ALL ON FUNCTION public.verify_and_activate_mother(TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_and_activate_mother(TEXT, TEXT, UUID, TEXT) TO authenticated;


CREATE OR REPLACE FUNCTION public.handle_staff_signup()
RETURNS TRIGGER AS $$
BEGIN
    IF NEW.email_confirmed_at IS NULL THEN
        RETURN NEW;
    END IF;

    UPDATE public.nurses
    SET user_id = NEW.id
    WHERE LOWER(email) = LOWER(NEW.email)
      AND user_id IS NULL;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;
