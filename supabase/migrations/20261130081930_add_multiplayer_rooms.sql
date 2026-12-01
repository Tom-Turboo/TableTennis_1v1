CREATE TABLE public.game_rooms (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE CHECK (code ~ '^[A-HJ-NP-Z2-9]{8}$'),
  host_id uuid NOT NULL REFERENCES auth.users (id) ON DELETE CASCADE,
  guest_id uuid REFERENCES auth.users (id) ON DELETE SET NULL,
  status text NOT NULL DEFAULT 'waiting' CHECK (status IN ('waiting', 'playing')),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (guest_id IS NULL OR guest_id <> host_id)
);

ALTER TABLE public.game_rooms ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.game_rooms FROM anon, authenticated;
GRANT SELECT ON TABLE public.game_rooms TO authenticated;

CREATE POLICY "Room members can read their room"
  ON public.game_rooms
  FOR SELECT
  TO authenticated
  USING (
    (SELECT auth.uid()) = host_id
    OR (SELECT auth.uid()) = guest_id
  );

CREATE FUNCTION public.create_game_room(p_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_code text := upper(trim(p_code));
  v_room public.game_rooms;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_code IS NULL OR v_code !~ '^[A-HJ-NP-Z2-9]{8}$' THEN
    RAISE EXCEPTION 'Invalid room code';
  END IF;

  DELETE FROM public.game_rooms
  WHERE created_at < now() - interval '24 hours';

  INSERT INTO public.game_rooms (code, host_id)
  VALUES (v_code, v_user_id)
  RETURNING * INTO v_room;

  RETURN jsonb_build_object(
    'id', v_room.id,
    'code', v_room.code,
    'host_id', v_room.host_id,
    'guest_id', v_room.guest_id,
    'status', v_room.status
  );
END;
$$;

CREATE FUNCTION public.join_game_room(p_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_code text := upper(trim(p_code));
  v_room public.game_rooms;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF v_code IS NULL OR v_code !~ '^[A-HJ-NP-Z2-9]{8}$' THEN
    RAISE EXCEPTION 'Invalid room code';
  END IF;

  UPDATE public.game_rooms
  SET guest_id = v_user_id
  WHERE code = v_code
    AND created_at >= now() - interval '24 hours'
    AND status = 'waiting'
    AND guest_id IS NULL
    AND host_id <> v_user_id
  RETURNING * INTO v_room;

  IF NOT FOUND THEN
    SELECT *
    INTO v_room
    FROM public.game_rooms
    WHERE code = v_code
      AND created_at >= now() - interval '24 hours'
      AND (host_id = v_user_id OR guest_id = v_user_id);

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Room not found or full';
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'id', v_room.id,
    'code', v_room.code,
    'host_id', v_room.host_id,
    'guest_id', v_room.guest_id,
    'status', v_room.status
  );
END;
$$;

CREATE FUNCTION public.start_game_room(p_room_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  UPDATE public.game_rooms
  SET status = 'playing'
  WHERE id = p_room_id
    AND host_id = auth.uid()
    AND guest_id IS NOT NULL
    AND status IN ('waiting', 'playing');

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Room is not ready to start';
  END IF;
END;
$$;

CREATE FUNCTION public.leave_game_room(p_room_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  UPDATE public.game_rooms
  SET guest_id = NULL, status = 'waiting'
  WHERE id = p_room_id
    AND guest_id = auth.uid();

  IF FOUND THEN
    RETURN;
  END IF;

  DELETE FROM public.game_rooms
  WHERE id = p_room_id
    AND host_id = auth.uid();

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Room not found';
  END IF;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.create_game_room(text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.join_game_room(text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.start_game_room(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.leave_game_room(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_game_room(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.join_game_room(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.start_game_room(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.leave_game_room(uuid) TO authenticated;

CREATE POLICY "Room members can receive private realtime messages"
  ON realtime.messages
  FOR SELECT
  TO authenticated
  USING (
    extension IN ('broadcast', 'presence')
    AND EXISTS (
      SELECT 1
      FROM public.game_rooms AS room
      WHERE ('table-tennis:' || room.id::text) = (SELECT realtime.topic())
        AND (
          room.host_id = (SELECT auth.uid())
          OR room.guest_id = (SELECT auth.uid())
        )
    )
  );

CREATE POLICY "Room members can send private realtime messages"
  ON realtime.messages
  FOR INSERT
  TO authenticated
  WITH CHECK (
    extension IN ('broadcast', 'presence')
    AND EXISTS (
      SELECT 1
      FROM public.game_rooms AS room
      WHERE ('table-tennis:' || room.id::text) = (SELECT realtime.topic())
        AND (
          room.host_id = (SELECT auth.uid())
          OR room.guest_id = (SELECT auth.uid())
        )
    )
  );