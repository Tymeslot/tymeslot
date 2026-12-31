/**
 * Dashboard Bundle
 *
 * Loaded on dashboard pages (/dashboard/*).
 */

import { initializeBundle } from "./bundle_utils"
import { ServerUrlField } from "../hooks/server_url_field"
import { ReminderCustomRow } from "../hooks/reminder_custom_row"
import { ContactSuggest } from "../hooks/contact_suggest"
import { installKeyboardClick } from "../keyboard_click"
import { ChartReadout } from "../hooks/chart_readout"
import { UnsavedChanges } from "../hooks/unsaved_changes"
import { EmbedPreview } from "../hooks/embed_preview"
import { MeetingTypeSortable } from "../hooks/meeting_type_sortable"
import { QuestionsSortable } from "../hooks/questions_sortable"
import { CalendarCanvas } from "../hooks/calendar_canvas"
import { DesktopReminders } from "../hooks/desktop_reminders"
import { DesktopReminderPermission } from "../hooks/desktop_reminder_permission"
import { DashboardTour } from "../hooks/dashboard_tour"
import { AgendaCountdown } from "../hooks/agenda_countdown"
import { WeekGridKeys } from "../hooks/week_grid_keys"

// Define dashboard-specific hooks
// (CustomColourPicker is already registered in CoreHooks and inherited via initializeBundle)
const DashboardHooks = {
  ServerUrlField,
  ReminderCustomRow,
  ContactSuggest,
  ChartReadout,
  UnsavedChanges,
  EmbedPreview,
  MeetingTypeSortable,
  QuestionsSortable,
  CalendarCanvas,
  DesktopReminders,
  DesktopReminderPermission,
  DashboardTour,
  AgendaCountdown,
  WeekGridKeys
};

// Enter and Space on agenda rows and cards that act as buttons.
installKeyboardClick(document);

// Initialize bundle with shared utility (handles retry logic, errors, telemetry)
initializeBundle("dashboard", DashboardHooks).catch(error => {
  console.error("Dashboard bundle initialization failed:", error);
});
