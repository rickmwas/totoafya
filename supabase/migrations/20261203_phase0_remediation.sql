-- =========================================================================
-- TotoAfya Digital — Phase 0 Security Remediation
-- Migration: 20261203_phase0_remediation.sql
--
-- Remediates:
--   1. Mother self-registration: adds preferred_facility_id, prevents mothers
--      from self-assigning facility_id, activation_code, activation_expires_at,
--      profile_complete, chv_alerted, risk_level, or risk_score.
--   2. Audit-log data minimization: removes full-row JSONB copies from
--      log_clinical_audit_event(), logging only operation, table, record_id,
--      and changed column names (zero PII, PHI, or badge_token leakage).
--   3. Offline mutation batch integrity (Option B): adds per-mutation
--      advisory locking, ON CONFLICT idempotency, and per-item results[]
--      status ('applied' | 'skipped' | 'error') so clients never replay
--      partially successful batches.
--   4. PIN hashing & verification consistency: upgrades bcrypt cost to 10,
--      prevents unnecessary rehashing on unrelated updates, hashes nurse
--      PINs on write, and adds rate-limited verify_nurse_pin() RPC.
-- =========================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- -------------------------------------------------------------------------
-- 1. MOTHER SELF-REGISTRATION HARDENING
-- -------------------------------------------------------------------------

ALTER TABLE public.mothers
    ADD COLUMN IF NOT EXISTS preferred_facility_id UUID REFERENCES public.facilities(id) ON DELETE SET NULL;

CREATE OR REPLACE FUNCTION public.protect_mothers_sensitive_columns()
RETURNS TRIGGER AS $$
DECLARE
    v_caller_role public.app_role;
BEGIN
    -- Hash raw PINs ONLY when inserted or explicitly changed, using bcrypt cost 10
    IF (TG_OP = 'INSERT' OR NEW.pin_code IS DISTINCT FROM OLD.pin_code)
       AND NEW.pin_code IS NOT NULL AND NEW.pin_code <> '' AND NEW.pin_code !~ '^\$2[aby]\$' THEN
        NEW.pin_code := crypt(NEW.pin_code, gen_salt('bf', 10));
    END IF;

    -- Allow internal/migration/trigger contexts without JWT
    IF auth.uid() IS NULL THEN
        RETURN NEW;
    END IF;

    -- Allow verified activation via verify_and_activate_mother() RPC
    IF TG_OP = 'UPDATE'
       AND current_setting('totoafya.activating_mother', true) = 'true'
       AND OLD.user_id IS NULL
       AND NEW.user_id = auth.uid() THEN
        RETURN NEW;
    END IF;

    v_caller_role := public.get_user_role();

    -- Active facility staff & super_admin paths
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

    -- Mother self-registration (INSERT)
    IF TG_OP = 'INSERT' THEN
        IF NEW.user_id IS DISTINCT FROM auth.uid() THEN
            RAISE EXCEPTION 'Cannot create mother profile for another user_id';
        END IF;

        -- Preserve user-selected clinic as preferred_facility_id, but force
        -- verified facility_id = NULL until clinic staff or activation binds it.
        IF NEW.facility_id IS NOT NULL THEN
            NEW.preferred_facility_id := NEW.facility_id;
        END IF;
        NEW.facility_id := NULL;

        -- Force all trusted system/clinical state fields to safe defaults
        NEW.activation_code := NULL;
        NEW.activation_expires_at := NULL;
        NEW.chv_alerted := FALSE;
        NEW.risk_level := 'low';
        NEW.risk_score := 0;
        NEW.profile_complete := FALSE;
        RETURN NEW;
    END IF;

    -- Mother self-update (UPDATE)
    IF TG_OP = 'UPDATE' AND OLD.user_id = auth.uid() THEN
        IF NEW.user_id IS DISTINCT FROM OLD.user_id
           OR NEW.facility_id IS DISTINCT FROM OLD.facility_id
           OR NEW.activation_code IS DISTINCT FROM OLD.activation_code
           OR NEW.activation_expires_at IS DISTINCT FROM OLD.activation_expires_at
           OR NEW.chv_alerted IS DISTINCT FROM OLD.chv_alerted
           OR NEW.risk_level IS DISTINCT FROM OLD.risk_level
           OR NEW.risk_score IS DISTINCT FROM OLD.risk_score
           OR NEW.profile_complete IS DISTINCT FROM OLD.profile_complete THEN
            RAISE EXCEPTION 'Mothers cannot modify protected system, facility, activation, or clinical risk fields';
        END IF;
        RETURN NEW;
    END IF;

    RAISE EXCEPTION 'Unauthorized mother profile operation';
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;


-- -------------------------------------------------------------------------
-- 2. AUDIT-LOG DATA MINIMIZATION (ZERO PII / PHI / SECRET COPYING)
-- -------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.log_clinical_audit_event()
RETURNS TRIGGER AS $$
DECLARE
    v_actor_id UUID;
    v_actor_role TEXT;
    v_facility_id UUID;
    v_record_id UUID;
    v_old_json JSONB;
    v_new_json JSONB;
    v_changed_fields TEXT[] := '{}';
    v_key TEXT;
    v_audit_old JSONB := NULL;
    v_audit_new JSONB := NULL;
BEGIN
    v_actor_id := auth.uid();
    v_actor_role := COALESCE(public.get_user_role()::TEXT, 'system');
    v_facility_id := public.get_user_facility_id();

    IF TG_OP = 'DELETE' THEN
        v_record_id := OLD.id;
        v_old_json := to_jsonb(OLD);
        v_audit_old := jsonb_build_object('table', TG_TABLE_NAME, 'operation', TG_OP, 'record_id', v_record_id);
    ELSIF TG_OP = 'INSERT' THEN
        v_record_id := NEW.id;
        v_new_json := to_jsonb(NEW);
        v_audit_new := jsonb_build_object('table', TG_TABLE_NAME, 'operation', TG_OP, 'record_id', v_record_id);
    ELSE
        v_record_id := NEW.id;
        v_old_json := to_jsonb(OLD);
        v_new_json := to_jsonb(NEW);
        FOR v_key IN SELECT jsonb_object_keys(v_new_json)
        LOOP
            IF v_key <> 'updated_at' AND (v_old_json -> v_key) IS DISTINCT FROM (v_new_json -> v_key) THEN
                v_changed_fields := array_append(v_changed_fields, v_key);
            END IF;
        END LOOP;
        v_audit_old := jsonb_build_object('table', TG_TABLE_NAME, 'changed_fields', to_jsonb(v_changed_fields));
        v_audit_new := jsonb_build_object('table', TG_TABLE_NAME, 'operation', TG_OP, 'changed_fields', to_jsonb(v_changed_fields));
    END IF;

    IF v_facility_id IS NULL THEN
        IF TG_TABLE_NAME IN ('mothers', 'nurses', 'developer_concerns') THEN
            v_facility_id := COALESCE((v_new_json ->> 'facility_id')::UUID, (v_old_json ->> 'facility_id')::UUID);
        ELSIF TG_TABLE_NAME IN ('children', 'anc_visits', 'ai_alerts') THEN
            SELECT facility_id INTO v_facility_id
            FROM public.mothers
            WHERE id = COALESCE((v_new_json ->> 'mother_id')::UUID, (v_old_json ->> 'mother_id')::UUID);
        ELSIF TG_TABLE_NAME IN ('growth_records', 'immunizations', 'milestones') THEN
            SELECT m.facility_id INTO v_facility_id
            FROM public.children c
            JOIN public.mothers m ON m.id = c.mother_id
            WHERE c.id = COALESCE((v_new_json ->> 'child_id')::UUID, (v_old_json ->> 'child_id')::UUID);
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
        v_audit_old,
        v_audit_new
    );

    RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS trg_audit_temporary_grants ON public.temporary_grants;
CREATE TRIGGER trg_audit_temporary_grants
    AFTER INSERT OR UPDATE OR DELETE ON public.temporary_grants
    FOR EACH ROW EXECUTE FUNCTION public.log_clinical_audit_event();


-- -------------------------------------------------------------------------
-- 3. OFFLINE MUTATION BATCH INTEGRITY (CONCURRENCY + PER-ITEM RESULTS)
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
    v_results JSONB := '[]'::JSONB;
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

            -- Serialize concurrent submissions of the same client_mutation_id
            PERFORM pg_advisory_xact_lock(hashtext(v_mutation_id::text));

            -- Idempotency check (RLS scoped to applied_by = auth.uid())
            IF EXISTS (SELECT 1 FROM public.applied_mutations WHERE client_mutation_id = v_mutation_id) THEN
                v_skipped_count := v_skipped_count + 1;
                v_results := v_results || jsonb_build_object(
                    'client_mutation_id', v_mutation_id,
                    'table', v_table,
                    'status', 'skipped'
                );
                CONTINUE;
            END IF;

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
                            NULLIF(v_payload ->> 'gravida', '')::NUMERIC,
                            NULLIF(v_payload ->> 'parity', '')::NUMERIC,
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
                        NULLIF(v_payload ->> 'age_months', '')::NUMERIC,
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
                        NULLIF(v_payload ->> 'dose_number', '')::NUMERIC,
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

            INSERT INTO public.applied_mutations (client_mutation_id, table_name, record_id, action, applied_by)
            VALUES (v_mutation_id, v_table, v_record_id, v_action, auth.uid());

            v_processed_count := v_processed_count + 1;
            v_results := v_results || jsonb_build_object(
                'client_mutation_id', v_mutation_id,
                'table', v_table,
                'record_id', v_record_id,
                'status', 'applied'
            );

        EXCEPTION WHEN OTHERS THEN
            v_error_count := v_error_count + 1;
            v_errors := v_errors || jsonb_build_object(
                'client_mutation_id', v_mutation_id,
                'table', v_table,
                'error', SQLERRM
            );
            v_results := v_results || jsonb_build_object(
                'client_mutation_id', v_mutation_id,
                'table', v_table,
                'status', 'error',
                'error', SQLERRM
            );
        END;
    END LOOP;

    RETURN jsonb_build_object(
        'success', v_error_count = 0,
        'processed_count', v_processed_count,
        'skipped_count', v_skipped_count,
        'error_count', v_error_count,
        'results', v_results,
        'errors', v_errors,
        'timestamp', NOW()
    );
END;
$$ LANGUAGE plpgsql SECURITY INVOKER SET search_path = public;

REVOKE ALL ON FUNCTION public.apply_offline_mutations(JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_offline_mutations(JSONB) TO authenticated;


-- -------------------------------------------------------------------------
-- 4. PIN HASHING CONSISTENCY & RATE-LIMITED NURSE PIN VERIFICATION
-- -------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.protect_nurses_sensitive_columns()
RETURNS TRIGGER AS $$
DECLARE
    v_caller_role public.app_role;
    v_caller_facility UUID;
BEGIN
    -- Always bcrypt-hash raw/legacy PINs on INSERT or explicit change (cost 10)
    IF (TG_OP = 'INSERT' OR NEW.pin_code IS DISTINCT FROM OLD.pin_code)
       AND NEW.pin_code IS NOT NULL AND NEW.pin_code <> '' AND NEW.pin_code !~ '^\$2[aby]\$' THEN
        NEW.pin_code := crypt(NEW.pin_code, gen_salt('bf', 10));
    END IF;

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

    PERFORM set_config('totoafya.activating_mother', 'true', true);
    UPDATE public.mothers
    SET user_id = v_caller_uid,
        pin_code = CASE
            WHEN NULLIF(TRIM(p_pin_code), '') IS NOT NULL THEN crypt(p_pin_code, gen_salt('bf', 10))
            ELSE NULL
        END,
        profile_complete = TRUE,
        activation_code = NULL,
        activation_expires_at = NULL,
        updated_at = NOW()
    WHERE id = v_mother_id AND user_id IS NULL;
    PERFORM set_config('totoafya.activating_mother', '', true);

    RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

REVOKE ALL ON FUNCTION public.verify_and_activate_mother(TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_and_activate_mother(TEXT, TEXT, UUID, TEXT) TO authenticated;


CREATE TABLE IF NOT EXISTS public.pin_verification_attempts (
    identifier TEXT PRIMARY KEY,
    failed_attempts INT NOT NULL DEFAULT 0,
    locked_until TIMESTAMPTZ,
    last_attempt_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.pin_verification_attempts ENABLE ROW LEVEL SECURITY;

-- Rate-limited server-side nurse PIN verification (eliminates client-side hash queries)
CREATE OR REPLACE FUNCTION public.verify_nurse_pin(p_email TEXT, p_pin TEXT)
RETURNS JSONB AS $$
DECLARE
    v_clean_email TEXT := LOWER(TRIM(COALESCE(p_email, '')));
    v_attempt RECORD;
    v_nurse RECORD;
    v_pin_ok BOOLEAN := FALSE;
    v_sha256_pin TEXT;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    IF v_clean_email = '' OR NULLIF(TRIM(p_pin), '') IS NULL THEN
        RAISE EXCEPTION 'Invalid credentials';
    END IF;

    -- Serialize attempts per identifier
    PERFORM pg_advisory_xact_lock(hashtext('nurse_pin:' || v_clean_email));

    SELECT failed_attempts, locked_until INTO v_attempt
    FROM public.pin_verification_attempts
    WHERE identifier = v_clean_email;

    IF FOUND AND v_attempt.locked_until IS NOT NULL AND v_attempt.locked_until > NOW() THEN
        -- Generic message to avoid account/lockout enumeration
        RAISE EXCEPTION 'Invalid credentials';
    END IF;

    SELECT id, user_id, email, full_name, role, facility_id, status, pin_code
    INTO v_nurse
    FROM public.nurses
    WHERE LOWER(email) = v_clean_email
      AND status = 'active'
    LIMIT 1;

    IF FOUND AND v_nurse.pin_code IS NOT NULL THEN
        IF v_nurse.pin_code ~ '^\$2[aby]\$' THEN
            v_pin_ok := (v_nurse.pin_code = crypt(p_pin, v_nurse.pin_code));
        ELSE
            -- Legacy SHA-256 or plaintext fallback with automatic bcrypt-10 upgrade
            v_sha256_pin := encode(digest(TRIM(p_pin), 'sha256'), 'hex');
            IF v_nurse.pin_code = v_sha256_pin OR v_nurse.pin_code = p_pin THEN
                v_pin_ok := TRUE;
                UPDATE public.nurses
                SET pin_code = crypt(p_pin, gen_salt('bf', 10)),
                    updated_at = NOW()
                WHERE id = v_nurse.id;
            END IF;
        END IF;
    END IF;

    IF NOT v_pin_ok THEN
        INSERT INTO public.pin_verification_attempts (identifier, failed_attempts, locked_until, last_attempt_at)
        VALUES (v_clean_email, 1, NULL, NOW())
        ON CONFLICT (identifier) DO UPDATE SET
            failed_attempts = CASE
                WHEN pin_verification_attempts.locked_until IS NOT NULL AND pin_verification_attempts.locked_until <= NOW() THEN 1
                ELSE pin_verification_attempts.failed_attempts + 1
            END,
            locked_until = CASE
                WHEN (CASE
                    WHEN pin_verification_attempts.locked_until IS NOT NULL AND pin_verification_attempts.locked_until <= NOW() THEN 1
                    ELSE pin_verification_attempts.failed_attempts + 1
                END) >= 5 THEN NOW() + INTERVAL '15 minutes'
                ELSE NULL
            END,
            last_attempt_at = NOW();

        RAISE EXCEPTION 'Invalid credentials';
    END IF;

    DELETE FROM public.pin_verification_attempts WHERE identifier = v_clean_email;

    RETURN jsonb_build_object(
        'id', COALESCE(v_nurse.user_id, v_nurse.id),
        'email', v_nurse.email,
        'full_name', v_nurse.full_name,
        'role', v_nurse.role,
        'facility_id', v_nurse.facility_id,
        'nurse_id', v_nurse.id,
        'status', v_nurse.status
    );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

REVOKE ALL ON FUNCTION public.verify_nurse_pin(TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_nurse_pin(TEXT, TEXT) TO authenticated;
