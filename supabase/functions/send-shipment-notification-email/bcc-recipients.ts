import type { SupabaseClient } from "@supabase/supabase-js";

export async function getShipmentUpdateBcc(
  supabase: Pick<SupabaseClient, "from">,
  deliveryId: string,
  recipientEmail: string,
): Promise<string[]> {
  try {
    return await loadShipmentUpdateBcc(supabase, deliveryId, recipientEmail);
  } catch {
    // Staff copies are best effort. Do not log customer data from query errors.
    console.error("Shipment staff BCC lookup failed", { deliveryId });
    return [];
  }
}

async function loadShipmentUpdateBcc(
  supabase: Pick<SupabaseClient, "from">,
  deliveryId: string,
  recipientEmail: string,
): Promise<string[]> {
  const { data: delivery, error: deliveryError } = await supabase
    .from("shipment_notification_email_deliveries")
    .select("staff_bcc_customer_ids")
    .eq("id", deliveryId)
    .single<{ staff_bcc_customer_ids: string[] }>();

  if (deliveryError || !delivery) {
    throw new Error("Shipment notification customer could not be loaded");
  }

  // Non-owner contact emails skip BCC, even when processed concurrently.
  if (delivery.staff_bcc_customer_ids.length === 0) return [];

  const { data: assignments, error: assignmentError } = await supabase
    .from("app_user_admin_assignments")
    .select(
      "operator:app_users!app_user_admin_assignments_admin_user_id_fkey!inner(email)",
    )
    .in("normal_user_id", delivery.staff_bcc_customer_ids)
    .overlaps("assignment_roles", ["sales", "operations"])
    .eq("operator.is_active", true)
    .is("operator.deleted_at", null)
    .in("operator.role", ["admin", "super_admin"])
    .returns<{ operator: { email: string } }[]>();

  if (assignmentError) {
    throw new Error(
      "Shipment notification staff recipients could not be loaded",
    );
  }

  const to = recipientEmail.trim().toLowerCase();
  return [
    ...new Set(
      (assignments ?? []).map(({ operator }) =>
        operator.email.trim().toLowerCase(),
      ),
    ),
  ].filter((email) => email !== "" && email !== to);
}
