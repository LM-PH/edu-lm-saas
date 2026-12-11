-- =========================================================================
-- MIGRACIÓN: Habilitar Eliminación Segura de Avisos/Comunicados Docentes
-- Ejecutar en el SQL Editor de Supabase
-- =========================================================================

-- 1. Asegurar política RLS FOR DELETE en comunicados (docente autor, staff y master)
DROP POLICY IF EXISTS "Docente y staff eliminan comunicados" ON public.comunicados;
CREATE POLICY "Docente y staff eliminan comunicados"
ON public.comunicados
FOR DELETE
TO authenticated
USING (
    autor_id = auth.uid()
    OR (SELECT rol::text FROM public.perfiles WHERE id = auth.uid()) IN ('admin', 'directivo', 'apoyo')
    OR public.es_el_master() = TRUE
);

-- 2. Asegurar política RLS FOR DELETE en comunicados_vistos
DROP POLICY IF EXISTS "Docente y staff eliminan lecturas comunicados" ON public.comunicados_vistos;
CREATE POLICY "Docente y staff eliminan lecturas comunicados"
ON public.comunicados_vistos
FOR DELETE
TO authenticated
USING (
    EXISTS (
        SELECT 1
        FROM public.comunicados c
        WHERE c.id = comunicados_vistos.comunicado_id
          AND (
              c.autor_id = auth.uid()
              OR (SELECT rol::text FROM public.perfiles WHERE id = auth.uid()) IN ('admin', 'directivo', 'apoyo')
              OR public.es_el_master() = TRUE
          )
    )
);

-- 3. Política RLS FOR DELETE en storage.objects para el bucket comunicados_adjuntos
DROP POLICY IF EXISTS "Personal y maestros eliminan adjuntos comunicados" ON storage.objects;
CREATE POLICY "Personal y maestros eliminan adjuntos comunicados"
ON storage.objects
FOR DELETE
TO authenticated
USING (
    bucket_id = 'comunicados_adjuntos'
    AND (
        (SELECT rol::text FROM public.perfiles WHERE id = auth.uid()) IN ('admin', 'maestro', 'directivo', 'apoyo')
        OR public.es_el_master() = TRUE
    )
);

-- 4. Función RPC atómica (SECURITY DEFINER) para eliminar un aviso/comunicado docente
--    junto con todas las copias enviadas en el mismo lote (grupos o alumnos de taller)
--    y sus registros de lectura (comunicados_vistos), garantizando que desaparezca
--    del perfil del estudiante o estudiantes destinatarios.
CREATE OR REPLACE FUNCTION public.eliminar_comunicado_docente(p_comunicado_ids uuid[])
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_perfil record;
    v_seed_count int := 0;
    v_unauthorized_count int := 0;
    v_all_ids uuid[] := ARRAY[]::uuid[];
    v_candidate_urls text[] := ARRAY[]::text[];
    v_orphan_urls text[] := ARRAY[]::text[];
    v_del_coms int := 0;
    v_del_vistos int := 0;
BEGIN
    IF v_uid IS NULL THEN
        RETURN json_build_object('success', false, 'error', 'Sesión no válida.');
    END IF;

    IF p_comunicado_ids IS NULL OR array_length(p_comunicado_ids, 1) IS NULL THEN
        RETURN json_build_object('success', false, 'error', 'No se especificó ningún aviso para eliminar.');
    END IF;

    SELECT id, rol::text AS rol, plantel_id, COALESCE(es_master, false) AS es_master
    INTO v_perfil
    FROM public.perfiles
    WHERE id = v_uid
    LIMIT 1;

    IF v_perfil IS NULL THEN
        RETURN json_build_object('success', false, 'error', 'Perfil de usuario no encontrado.');
    END IF;

    SELECT COUNT(*)
    INTO v_seed_count
    FROM public.comunicados
    WHERE id = ANY(p_comunicado_ids);

    IF v_seed_count = 0 THEN
        RETURN json_build_object('success', false, 'error', 'El aviso ya no existe o fue eliminado previamente.');
    END IF;

    -- Validar permisos sobre todos los avisos solicitados
    SELECT COUNT(*)
    INTO v_unauthorized_count
    FROM public.comunicados c
    WHERE c.id = ANY(p_comunicado_ids)
      AND NOT (
          COALESCE(v_perfil.es_master, false) = true
          OR (
              (c.autor_id = v_uid OR v_perfil.rol IN ('admin', 'directivo', 'apoyo'))
              AND (v_perfil.plantel_id IS NULL OR c.plantel_id IS NULL OR c.plantel_id = v_perfil.plantel_id)
          )
      );

    IF v_unauthorized_count > 0 THEN
        RETURN json_build_object('success', false, 'error', 'Solo puedes eliminar los avisos que tú mismo hayas enviado en tu plantel.');
    END IF;

    -- Expandir al lote completo si fue un envío masivo (ej. taller con muchos alumnos)
    SELECT COALESCE(ARRAY_AGG(DISTINCT c2.id), ARRAY[]::uuid[])
    INTO v_all_ids
    FROM public.comunicados c1
    JOIN public.comunicados c2
      ON c2.autor_id = c1.autor_id
     AND COALESCE(c2.plantel_id::text, '') = COALESCE(c1.plantel_id::text, '')
     AND COALESCE(c2.tipo, '') = COALESCE(c1.tipo, '')
     AND c2.titulo = c1.titulo
     AND c2.mensaje = c1.mensaje
     AND COALESCE(c2.archivo_url, '') = COALESCE(c1.archivo_url, '')
     AND c2.fecha_envio BETWEEN (c1.fecha_envio - interval '5 seconds') AND (c1.fecha_envio + interval '5 seconds')
    WHERE c1.id = ANY(p_comunicado_ids);

    IF array_length(v_all_ids, 1) IS NULL THEN
        v_all_ids := p_comunicado_ids;
    END IF;

    -- Recopilar URLs de archivos adjuntos que podrían quedar huérfanos
    SELECT COALESCE(ARRAY_AGG(DISTINCT archivo_url), ARRAY[]::text[])
    INTO v_candidate_urls
    FROM public.comunicados
    WHERE id = ANY(v_all_ids)
      AND archivo_url IS NOT NULL
      AND btrim(archivo_url) <> '';

    -- Eliminar lecturas vinculadas
    DELETE FROM public.comunicados_vistos
    WHERE comunicado_id = ANY(v_all_ids);
    GET DIAGNOSTICS v_del_vistos = ROW_COUNT;

    -- Eliminar los comunicados (desaparecen del perfil de todos los alumnos destinatarios)
    DELETE FROM public.comunicados
    WHERE id = ANY(v_all_ids);
    GET DIAGNOSTICS v_del_coms = ROW_COUNT;

    IF v_del_coms = 0 THEN
        RETURN json_build_object('success', false, 'error', 'No se encontró el aviso para eliminar.');
    END IF;

    -- Determinar qué adjuntos ya no son referenciados por ningún otro comunicado
    IF array_length(v_candidate_urls, 1) IS NOT NULL THEN
        SELECT COALESCE(ARRAY_AGG(u), ARRAY[]::text[])
        INTO v_orphan_urls
        FROM unnest(v_candidate_urls) AS u
        WHERE NOT EXISTS (
            SELECT 1 FROM public.comunicados rem WHERE rem.archivo_url = u
        );
    END IF;

    RETURN json_build_object(
        'success', true,
        'deleted_comunicados', v_del_coms,
        'deleted_vistos', v_del_vistos,
        'orphan_archivo_urls', v_orphan_urls
    );
EXCEPTION WHEN OTHERS THEN
    RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

GRANT EXECUTE ON FUNCTION public.eliminar_comunicado_docente(uuid[]) TO authenticated;
