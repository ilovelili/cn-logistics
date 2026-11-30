-- Keep independent customer and internal deliveries in the existing retry queue.
ALTER TABLE public.shipment_notification_email_deliveries
  ADD COLUMN delivery_audience text NOT NULL DEFAULT 'customer'
    CHECK (delivery_audience IN ('customer', 'internal')),
  DROP CONSTRAINT shipment_notification_email_deliveries_notification_id_key;

CREATE UNIQUE INDEX shipment_email_customer_notification_unique
  ON public.shipment_notification_email_deliveries (notification_id)
  WHERE delivery_audience = 'customer';
CREATE UNIQUE INDEX shipment_email_internal_recipient_unique
  ON public.shipment_notification_email_deliveries
    (notification_id, lower(trim(recipient_email)))
  WHERE delivery_audience = 'internal';

DROP TRIGGER assign_shipment_staff_bcc_after_insert ON public.shipment_notifications;
DROP FUNCTION public.assign_shipment_staff_bcc_delivery();
-- Retain the retired staff_bcc_customer_ids column for historical delivery data.

CREATE FUNCTION public.queue_internal_shipment_notification_emails()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  WITH batches AS (
    SELECT
      (array_agg(delivery.id ORDER BY delivery.id))[1] AS source_delivery_id,
      array_agg(DISTINCT notification.recipient_user_id) AS customer_ids
    FROM inserted_notifications AS notification
    JOIN public.shipment_notification_email_deliveries AS delivery
      ON delivery.notification_id = notification.id
      AND delivery.delivery_audience = 'customer'
    GROUP BY notification.shipment_job_id, notification.previous_status,
      notification.current_status, notification.change_details
  )
  INSERT INTO public.shipment_notification_email_deliveries (
    notification_id, shipment_job_id, recipient_email, delivery_audience,
    previous_status, current_status, invoice_number, awb_bl_number,
    origin, destination, change_details
  )
  SELECT source.notification_id, source.shipment_job_id, staff.email, 'internal',
    source.previous_status, source.current_status, source.invoice_number,
    source.awb_bl_number, source.origin, source.destination, source.change_details
  FROM batches
  JOIN public.shipment_notification_email_deliveries AS source
    ON source.id = batches.source_delivery_id
  CROSS JOIN LATERAL (
    SELECT DISTINCT lower(trim(operator.email)) AS email
    FROM public.app_user_admin_assignments AS assignment
    JOIN public.app_users AS operator ON operator.id = assignment.admin_user_id
    WHERE assignment.normal_user_id = ANY(batches.customer_ids)
      AND assignment.assignment_roles && ARRAY['sales', 'operations']::text[]
      AND operator.role IN ('admin', 'super_admin')
      AND operator.is_active = true
      AND operator.deleted_at IS NULL
      AND NULLIF(trim(operator.email), '') IS NOT NULL
  ) AS staff
  ON CONFLICT DO NOTHING;
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.queue_internal_shipment_notification_emails()
  FROM PUBLIC, anon, authenticated;

CREATE TRIGGER queue_internal_shipment_emails_after_insert
AFTER INSERT ON public.shipment_notifications
REFERENCING NEW TABLE AS inserted_notifications
FOR EACH STATEMENT EXECUTE FUNCTION public.queue_internal_shipment_notification_emails();

DROP FUNCTION public.claim_shipment_notification_email(uuid);
CREATE FUNCTION public.claim_shipment_notification_email(target_delivery_id uuid)
RETURNS TABLE (
  id uuid, shipment_job_id uuid, recipient_email text,
  previous_status text, current_status text, invoice_number text,
  awb_bl_number text, origin text, destination text, change_details jsonb,
  delivery_audience text
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE public.shipment_notification_email_deliveries AS delivery
  SET delivery_status = 'sending', attempts = delivery.attempts + 1,
    last_error = NULL, updated_at = now()
  WHERE delivery.id = target_delivery_id
    AND (delivery.delivery_status IN ('pending', 'failed') OR (
      delivery.delivery_status = 'sending'
      AND delivery.updated_at < now() - interval '15 minutes'
    ))
    AND delivery.attempts < 5
  RETURNING delivery.id, delivery.shipment_job_id, delivery.recipient_email,
    delivery.previous_status, delivery.current_status, delivery.invoice_number,
    delivery.awb_bl_number, delivery.origin, delivery.destination,
    delivery.change_details, delivery.delivery_audience;
$$;

REVOKE ALL ON FUNCTION public.claim_shipment_notification_email(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_shipment_notification_email(uuid)
  TO service_role;

-- No historical notifications are re-sent or backfilled.
NOTIFY pgrst, 'reload schema';
