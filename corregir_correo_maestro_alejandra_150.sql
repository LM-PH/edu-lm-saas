-- ==============================================================================
-- CORRECCIÓN DE CORREO Y NOMBRE DE DOCENTE - ESCUELA SECUNDARIA TÉCNICA 150
-- Plantel ID: ca815023-26c1-4f16-8da4-1cf7ef6cc4d0
-- Usuario ID: beed5e67-ac71-4212-982d-3f044928ac41
-- De: maestro1@edulm.local (Maestro Ciencias)
-- A:  alejandra9_15@hotmail.com (Profra. Alejandra Guadalupe García Pimentel)
-- Conservando todas las asignaciones, calificaciones, comunicados e historial.
-- ==============================================================================

DO $$
DECLARE
    v_plantel_id uuid := 'ca815023-26c1-4f16-8da4-1cf7ef6cc4d0';
    v_user_id    uuid := 'beed5e67-ac71-4212-982d-3f044928ac41';
    v_old_email  text := 'maestro1@edulm.local';
    v_new_email  text := 'alejandra9_15@hotmail.com';
    v_new_name   text := 'Profra. Alejandra Guadalupe García Pimentel';
    v_rows       int  := 0;
BEGIN
    -- 1. Actualizar correo y metadata en auth.users
    UPDATE auth.users
    SET email = v_new_email,
        raw_user_meta_data = COALESCE(raw_user_meta_data, '{}'::jsonb) || jsonb_build_object(
            'email', v_new_email,
            'nombre', v_new_name
        ),
        updated_at = now()
    WHERE id = v_user_id
      AND (email = v_old_email OR email = v_new_email);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RAISE NOTICE 'auth.users actualizado: %', v_rows;

    -- 2. Actualizar correo en auth.identities
    UPDATE auth.identities
    SET identity_data = COALESCE(identity_data, '{}'::jsonb) || jsonb_build_object('email', v_new_email),
        updated_at = now()
    WHERE user_id = v_user_id
      AND provider = 'email';
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RAISE NOTICE 'auth.identities actualizado: %', v_rows;

    -- 3. Actualizar perfiles_permitidos
    UPDATE public.perfiles_permitidos
    SET email = v_new_email,
        nombre = v_new_name
    WHERE plantel_id = v_plantel_id
      AND (email = v_old_email OR email = v_new_email);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RAISE NOTICE 'public.perfiles_permitidos actualizado: %', v_rows;

    -- 4. Actualizar perfiles
    UPDATE public.perfiles
    SET nombre = v_new_name
    WHERE id = v_user_id
      AND plantel_id = v_plantel_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RAISE NOTICE 'public.perfiles actualizado: %', v_rows;

    -- 5. Actualizar asignaciones_maestros
    UPDATE public.asignaciones_maestros
    SET docente_email = v_new_email,
        docente_nombre = v_new_name
    WHERE plantel_id = v_plantel_id
      AND (docente_email = v_old_email OR docente_email = v_new_email);
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RAISE NOTICE 'public.asignaciones_maestros actualizado: %', v_rows;

    -- 6. Actualizar horarios_maestros y asignaciones_docentes (si existen registros)
    UPDATE public.horarios_maestros
    SET maestro_email = v_new_email
    WHERE plantel_id = v_plantel_id
      AND maestro_email = v_old_email;

    UPDATE public.asignaciones_docentes
    SET docente_email = v_new_email
    WHERE docente_email = v_old_email;
END $$;

-- Verificación
SELECT id, email, nombre, rol, estado, plantel_id
FROM public.perfiles_permitidos
WHERE email = 'alejandra9_15@hotmail.com';

SELECT id, nombre, rol, plantel_id
FROM public.perfiles
WHERE id = 'beed5e67-ac71-4212-982d-3f044928ac41';

SELECT id, docente_email, docente_nombre, materia, grupo_id
FROM public.asignaciones_maestros
WHERE docente_email = 'alejandra9_15@hotmail.com';
