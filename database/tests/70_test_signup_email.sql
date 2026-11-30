-- A brand-new sign-up gets a profile WITH its email, even though the legacy
-- on_auth_user_created trigger fires before 0006's trigger.
DO $$
DECLARE v_id uuid := gen_random_uuid(); v_email text;
BEGIN
  INSERT INTO auth.users (id, email, raw_user_meta_data)
  VALUES (v_id, 'newcreator@example.com', '{"creator_name":"New Creator"}');
  SELECT email INTO v_email FROM public.creator_profiles WHERE id = v_id;
  IF v_email IS DISTINCT FROM 'newcreator@example.com' THEN
    RAISE EXCEPTION 'new sign-up profile email is %, expected newcreator@example.com', v_email;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.creator_preferences WHERE creator_id = v_id) THEN
    RAISE EXCEPTION 'preferences row not created for new sign-up';
  END IF;
  DELETE FROM auth.users WHERE id = v_id;
END $$;
\echo 'signup_email: ok'
