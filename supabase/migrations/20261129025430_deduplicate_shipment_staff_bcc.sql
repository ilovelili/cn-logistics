-- Persist one BCC owner for each INSERT's shipment-update fanout before commit.
ALTER TABLE public.shipment_notification_email_deliveries
  ADD COLUMN staff_bcc_customer_ids uuid[] NOT NULL DEFAULT ARRAY[]::uuid[];

CREATE FUNCTION public.assign_shipment_staff_bcc_delivery()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  WITH batches AS (
    SELECT
      (array_agg(delivery.id ORDER BY delivery.id))[1] AS owner_id,
      array_agg(DISTINCT notification.recipient_user_id) AS customer_ids
    FROM inserted_notifications AS notification
    JOIN public.shipment_notification_email_deliveries AS delivery
      ON delivery.notification_id = notification.id
    GROUP BY notification.shipment_job_id, notification.previous_status,
      notification.current_status, notification.change_details
  )
  UPDATE public.shipment_notification_email_deliveries AS delivery
  SET staff_bcc_customer_ids = batches.customer_ids
  FROM batches
  WHERE delivery.id = batches.owner_id;
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.assign_shipment_staff_bcc_delivery()
  FROM PUBLIC, anon, authenticated;

CREATE TRIGGER assign_shipment_staff_bcc_after_insert
AFTER INSERT ON public.shipment_notifications
REFERENCING NEW TABLE AS inserted_notifications
FOR EACH STATEMENT EXECUTE FUNCTION public.assign_shipment_staff_bcc_delivery();

-- Existing queued notifications intentionally retain an empty BCC list.
NOTIFY pgrst, 'reload schema';
