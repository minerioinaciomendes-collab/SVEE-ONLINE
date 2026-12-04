-- Keep attendance submitted with a roster correction outside official exam_entries
-- until a central administrator approves the correction.
ALTER TABLE public.jury_roster_corrections
  ADD COLUMN IF NOT EXISTS pending_entry jsonb;

COMMENT ON COLUMN public.jury_roster_corrections.pending_entry IS
  'Full exam-entry payload held pending; inserted into exam_entries only when this correction is approved.';

CREATE OR REPLACE FUNCTION public.submit_exam_entry_with_correction(
  p_entry jsonb,
  p_correction jsonb DEFAULT NULL::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
DECLARE
  new_entry_id uuid;
  new_request_id uuid;
  roster_row public.jury_rosters%rowtype;
  entry_discipline text;
  entry_area text;
  entry_is_ninth boolean;
BEGIN
  entry_discipline := nullif(trim(coalesce(p_entry->>'discipline','')), '');
  SELECT (name ~* '9.*classe') INTO entry_is_ninth
  FROM public.exam_classes WHERE id = (p_entry->>'class_id')::uuid;

  IF coalesce(entry_is_ninth, false) THEN
    entry_area := CASE lower(entry_discipline)
      WHEN 'biologia' THEN 'Matemática'
      WHEN 'física' THEN 'Matemática'
      WHEN 'matemática' THEN 'Matemática'
      WHEN 'química' THEN 'Matemática'
      WHEN 'geografia' THEN 'Língua Portuguesa'
      WHEN 'história' THEN 'Língua Portuguesa'
      WHEN 'língua inglesa' THEN 'Língua Portuguesa'
      WHEN 'língua portuguesa' THEN 'Língua Portuguesa'
      ELSE NULL
    END;
    IF entry_area IS NULL THEN
      RAISE EXCEPTION 'A disciplina da 9.ª classe não está associada a uma disciplina de referência válida.';
    END IF;
  END IF;

  IF p_correction IS NOT NULL AND jsonb_typeof(p_correction) = 'object' THEN
    SELECT * INTO roster_row
    FROM public.jury_rosters
    WHERE id = (p_correction->>'roster_id')::uuid
      AND centre_id = (p_entry->>'centre_id')::uuid
      AND class_id = (p_entry->>'class_id')::uuid
      AND jury_number = (p_entry->>'jury_number')::integer
      AND ((coalesce(entry_is_ninth,false) AND discipline IS NOT DISTINCT FROM entry_area)
        OR (NOT coalesce(entry_is_ninth,false) AND discipline IS NULL))
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'O cadastro de propostos deste júri/disciplina de referência não corresponde à selecção.';
    END IF;

    IF (p_correction->>'new_proposed_h')::integer < 0
       OR (p_correction->>'new_proposed_m')::integer < 0
       OR length(trim(coalesce(p_correction->>'reason',''))) < 5 THEN
      RAISE EXCEPTION 'Indique valores não negativos e um motivo com pelo menos cinco caracteres.';
    END IF;

    IF (p_entry->>'present_h')::integer < 0
       OR (p_entry->>'present_m')::integer < 0
       OR (p_entry->>'present_h')::integer > (p_correction->>'new_proposed_h')::integer
       OR (p_entry->>'present_m')::integer > (p_correction->>'new_proposed_m')::integer THEN
      RAISE EXCEPTION 'Os presentes não podem exceder os novos propostos indicados na retificação.';
    END IF;

    INSERT INTO public.jury_roster_corrections
      (roster_id, class_id, centre_id, jury_number, discipline,
       old_proposed_h, old_proposed_m, new_proposed_h, new_proposed_m,
       reason, submitted_by, pending_entry)
    VALUES
      (roster_row.id, roster_row.class_id, roster_row.centre_id, roster_row.jury_number, roster_row.discipline,
       roster_row.proposed_h, roster_row.proposed_m,
       (p_correction->>'new_proposed_h')::integer,
       (p_correction->>'new_proposed_m')::integer,
       trim(p_correction->>'reason'),
       (select auth.uid()),
       p_entry)
    RETURNING id INTO new_request_id;

    -- Deliberately do not insert into exam_entries here.
    RETURN new_request_id;
  END IF;

  INSERT INTO public.exam_entries
    (exam_date, centre_id, class_id, jury, jury_number, grade, discipline,
     proposed_h, proposed_m, present_h, present_m, created_by)
  VALUES
    ((p_entry->>'exam_date')::date,
     (p_entry->>'centre_id')::uuid,
     (p_entry->>'class_id')::uuid,
     p_entry->>'jury',
     (p_entry->>'jury_number')::integer,
     p_entry->>'grade',
     p_entry->>'discipline',
     (p_entry->>'proposed_h')::integer,
     (p_entry->>'proposed_m')::integer,
     (p_entry->>'present_h')::integer,
     (p_entry->>'present_m')::integer,
     (select auth.uid()))
  RETURNING id INTO new_entry_id;

  RETURN new_entry_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.decide_jury_roster_correction(
  p_request_id uuid,
  p_approve boolean,
  p_note text DEFAULT NULL::text
)
RETURNS void
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
DECLARE
  req public.jury_roster_corrections%rowtype;
  pending jsonb;
BEGIN
  IF NOT public.is_central_user() THEN
    RAISE EXCEPTION 'Apenas o Administrador Central pode decidir retificações.';
  END IF;

  SELECT * INTO req
  FROM public.jury_roster_corrections
  WHERE id = p_request_id AND status = 'pending'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Esta retificação já foi decidida ou não está disponível.';
  END IF;

  IF p_approve THEN
    UPDATE public.jury_rosters
    SET proposed_h = req.new_proposed_h,
        proposed_m = req.new_proposed_m,
        updated_by = (select auth.uid()),
        updated_at = now()
    WHERE id = req.roster_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'O cadastro original deste júri já não existe.';
    END IF;

    -- The attendance row is created only after the roster has been approved.
    -- This function is transactional: if the insert fails, the roster update
    -- and the status change are rolled back together.
    pending := req.pending_entry;
    IF pending IS NOT NULL THEN
      INSERT INTO public.exam_entries
        (exam_date, centre_id, class_id, jury, jury_number, grade, discipline,
         proposed_h, proposed_m, present_h, present_m, created_by)
      VALUES
        ((pending->>'exam_date')::date,
         (pending->>'centre_id')::uuid,
         (pending->>'class_id')::uuid,
         pending->>'jury',
         (pending->>'jury_number')::integer,
         pending->>'grade',
         pending->>'discipline',
         req.new_proposed_h,
         req.new_proposed_m,
         (pending->>'present_h')::integer,
         (pending->>'present_m')::integer,
         (select auth.uid()));
    END IF;
  END IF;

  UPDATE public.jury_roster_corrections
  SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
      decided_by = (select auth.uid()),
      decided_at = now(),
      decision_note = nullif(trim(coalesce(p_note,'')), '')
  WHERE id = p_request_id AND status = 'pending';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'A decisão já foi registada por outro administrador.';
  END IF;
END;
$function$;
