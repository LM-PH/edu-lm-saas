-- =========================================================================
-- MIGRACIÓN: Habilitar Eliminación Segura de Reportes Docentes y Avisos
-- Ejecutar en el SQL Editor de Supabase
-- =========================================================================

-- 1. Políticas RLS FOR DELETE en reportes_conducta
DROP POLICY IF EXISTS "Docente y staff eliminan reportes" ON public.reportes_conducta;
CREATE POLICY "Docente y staff eliminan reportes"
ON public.reportes_conducta
FOR DELETE
TO authenticated
USING (
    autor_id = auth.uid()
    OR (SELECT rol::text FROM public.perfiles WHERE id = auth.uid()) IN ('admin', 'directivo', 'apoyo')
    OR public.es_el_master() = TRUE
);

-- 2. Políticas RLS FOR DELETE en citatorios
DROP POLICY IF EXISTS "Docente y staff eliminan citatorios" ON public.citatorios;
CREATE POLICY "Docente y staff eliminan citatorios"
ON public.citatorios
FOR DELETE
TO authenticated
USING (
    emisor_id = auth.uid()
    OR (SELECT rol::text FROM public.perfiles WHERE id = auth.uid()) IN ('admin', 'directivo', 'apoyo')
    OR public.es_el_master() = TRUE
);

-- 3. Políticas RLS FOR DELETE en comunicados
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

-- 4. Función RPC atómica (SECURITY DEFINER) para eliminar un reporte docente
--    junto con sus comunicados, lecturas (comunicados_vistos), citatorios
--    y escalamientos automáticos vinculados.
CREATE OR REPLACE FUNCTION public.eliminar_reporte_docente(p_reporte_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid uuid := auth.uid();
    v_perfil record;
    v_rep record;
    v_aud text;
    v_win_start timestamptz;
    v_win_end timestamptz;
    v_is_prio boolean;
    v_com_ids uuid[] := ARRAY[]::uuid[];
    v_cit_ids uuid[] := ARRAY[]::uuid[];
    v_rep_ids uuid[];
    v_del_coms int := 0;
    v_del_cits int := 0;
    v_del_reps int := 0;
BEGIN
    IF v_uid IS NULL THEN
        RETURN json_build_object('success', false, 'error', 'Sesión no válida.');
    END IF;

    SELECT id, rol::text AS rol, plantel_id, COALESCE(es_master, false) AS es_master
    INTO v_perfil
    FROM public.perfiles
    WHERE id = v_uid
    LIMIT 1;

    SELECT *
    INTO v_rep
    FROM public.reportes_conducta
    WHERE id = p_reporte_id
    LIMIT 1;

    IF v_rep IS NULL THEN
        RETURN json_build_object('success', false, 'error', 'El reporte ya no existe o fue eliminado previamente.');
    END IF;

    IF NOT (
        COALESCE(v_perfil.es_master, false) = true
        OR (
            (v_rep.autor_id = v_uid OR v_perfil.rol IN ('admin', 'directivo', 'apoyo'))
            AND (v_perfil.plantel_id IS NULL OR v_rep.plantel_id IS NULL OR v_rep.plantel_id = v_perfil.plantel_id)
        )
    ) THEN
        RETURN json_build_object('success', false, 'error', 'Solo puedes eliminar los reportes que tú mismo hayas elaborado en tu plantel.');
    END IF;

    v_aud := 'Alumno_' || v_rep.alumno_id::text;
    v_rep_ids := ARRAY[p_reporte_id];

    IF v_rep.fecha IS NOT NULL THEN
        v_win_start := v_rep.fecha - interval '15 seconds';
        v_win_end := v_rep.fecha + interval '30 seconds';
    END IF;

    v_is_prio := (UPPER(COALESCE(v_rep.descripcion, '')) LIKE '%PRIORITARIA%') OR (v_rep.gravedad = 'N/A');

    -- Comunicados referenciando el reporte explícitamente o emitidos por el mismo autor en la ventana de tiempo
    SELECT COALESCE(ARRAY_AGG(DISTINCT c.id), ARRAY[]::uuid[])
    INTO v_com_ids
    FROM public.comunicados c
    WHERE c.audiencia = v_aud
      AND (
          c.mensaje ILIKE ('%[REF_REPORTE: ' || p_reporte_id::text || ']%')
          OR (
              v_win_start IS NOT NULL
              AND c.autor_id = v_rep.autor_id
              AND c.fecha_envio BETWEEN v_win_start AND v_win_end
              AND (
                  c.titulo ILIKE '%Aviso de Incidencia%'
                  OR c.titulo ILIKE '%CITATORIO%'
              )
          )
      );

    -- Citatorios referenciados en esos comunicados
    SELECT COALESCE(ARRAY_AGG(DISTINCT m[1]::uuid), ARRAY[]::uuid[])
    INTO v_cit_ids
    FROM public.comunicados c,
         LATERAL regexp_matches(COALESCE(c.mensaje, ''), '\[REF_CITATORIO:\s*([a-f0-9-]+)\]', 'gi') AS m
    WHERE c.id = ANY(v_com_ids);

    -- Citatorios cercanos por ventana de tiempo (para reportes previos a v257)
    IF v_win_start IS NOT NULL THEN
        SELECT COALESCE(ARRAY(
            SELECT DISTINCT x FROM unnest(
                v_cit_ids || COALESCE((
                    SELECT ARRAY_AGG(cit.id)
                    FROM public.citatorios cit
                    WHERE cit.alumno_id = v_rep.alumno_id
                      AND cit.emisor_id = v_rep.autor_id
                      AND cit.creado_en BETWEEN v_win_start AND v_win_end
                      AND (
                          (v_is_prio AND cit.tipo = 'Atención Prioritaria')
                          OR COALESCE(cit.motivo, '') LIKE '%Protocolo:%'
                          OR cit.id = ANY(v_cit_ids)
                      )
                ), ARRAY[]::uuid[])
            ) AS x
        ), ARRAY[]::uuid[])
        INTO v_cit_ids;

        -- Reportes de escalamiento automático generados en la misma ventana
        SELECT COALESCE(ARRAY(
            SELECT DISTINCT x FROM unnest(
                v_rep_ids || COALESCE((
                    SELECT ARRAY_AGG(ar.id)
                    FROM public.reportes_conducta ar
                    WHERE ar.alumno_id = v_rep.alumno_id
                      AND ar.autor_id = v_rep.autor_id
                      AND ar.descripcion ILIKE '%[AUTOMÁTICO] Escalamiento%'
                      AND ar.fecha BETWEEN v_win_start AND v_win_end
                ), ARRAY[]::uuid[])
            ) AS x
        ), ARRAY[p_reporte_id])
        INTO v_rep_ids;
    END IF;

    -- Comunicados adicionales vinculados a los citatorios encontrados
    IF array_length(v_cit_ids, 1) IS NOT NULL THEN
        SELECT COALESCE(ARRAY(
            SELECT DISTINCT x FROM unnest(
                v_com_ids || COALESCE((
                    SELECT ARRAY_AGG(c.id)
                    FROM public.comunicados c
                    WHERE c.audiencia = v_aud
                      AND EXISTS (
                          SELECT 1 FROM unnest(v_cit_ids) cid
                          WHERE c.mensaje ILIKE ('%' || cid::text || '%')
                      )
                ), ARRAY[]::uuid[])
            ) AS x
        ), ARRAY[]::uuid[])
        INTO v_com_ids;
    END IF;

    IF array_length(v_com_ids, 1) IS NOT NULL THEN
        DELETE FROM public.comunicados_vistos WHERE comunicado_id = ANY(v_com_ids);
        DELETE FROM public.comunicados WHERE id = ANY(v_com_ids);
        GET DIAGNOSTICS v_del_coms = ROW_COUNT;
    END IF;

    IF array_length(v_cit_ids, 1) IS NOT NULL THEN
        DELETE FROM public.citatorios WHERE id = ANY(v_cit_ids);
        GET DIAGNOSTICS v_del_cits = ROW_COUNT;
    END IF;

    DELETE FROM public.reportes_conducta WHERE id = ANY(v_rep_ids);
    GET DIAGNOSTICS v_del_reps = ROW_COUNT;

    IF v_del_reps = 0 THEN
        RETURN json_build_object('success', false, 'error', 'No se encontró el registro para eliminar.');
    END IF;

    RETURN json_build_object(
        'success', true,
        'deleted_reportes', v_del_reps,
        'deleted_citatorios', v_del_cits,
        'deleted_comunicados', v_del_coms
    );
EXCEPTION WHEN OTHERS THEN
    RETURN json_build_object('success', false, 'error', SQLERRM);
END;
$$;

GRANT EXECUTE ON FUNCTION public.eliminar_reporte_docente(uuid) TO authenticated;
