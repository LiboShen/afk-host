//
//  host_lifecycle_linux.cc
//  Flutter Host - Linux
//
//  Closing the window hides it and leaves terminal sessions running, which is
//  not obvious the first time. Dart owns that explanation, so the close is
//  always deferred: the delete-event is refused and the window hides itself
//  once the answer comes back.
//
//  Native half of the "app.afkdev.app_host" lifecycle subset. Linux asks only
//  the close question; quit arrives as a signal, not as a menu item.
//

#include "host_lifecycle_linux.h"

namespace {

// The channel Dart answers on and the window it answers about. Created once
// and deliberately never freed: the process has exactly one window, and an
// answer arriving during teardown must still find somewhere to land.
struct HostLifecycle {
  FlMethodChannel* channel;
  GtkWindow* window;
  // Whether a notice is already on screen, so a second close cannot stack a
  // second one behind it.
  gboolean asking;
};

void HideIfConfirmed(GObject* channel,
                     GAsyncResult* result,
                     gpointer user_data) {
  HostLifecycle* self = static_cast<HostLifecycle*>(user_data);
  self->asking = FALSE;

  g_autoptr(GError) error = nullptr;
  g_autoptr(FlMethodResponse) response = fl_method_channel_invoke_method_finish(
      FL_METHOD_CHANNEL(channel), result, &error);

  // Anything other than an explicit "no" hides the window, so a host that
  // cannot answer behaves the way it did before there were prompts at all.
  if (response == nullptr) {
    g_warning("Close notice went unanswered: %s", error->message);
    gtk_widget_hide(GTK_WIDGET(self->window));
    return;
  }

  FlValue* answer = fl_method_response_get_result(response, nullptr);
  gboolean may_hide = answer == nullptr ||
                      fl_value_get_type(answer) != FL_VALUE_TYPE_BOOL ||
                      fl_value_get_bool(answer);
  if (may_hide) {
    gtk_widget_hide(GTK_WIDGET(self->window));
  }
}

gboolean OnDeleteEvent(GtkWidget* widget, GdkEvent* event, gpointer user_data) {
  (void)widget;
  (void)event;
  HostLifecycle* self = static_cast<HostLifecycle*>(user_data);

  if (!self->asking) {
    self->asking = TRUE;
    fl_method_channel_invoke_method(self->channel, "confirmWindowClose",
                                    nullptr, nullptr, HideIfConfirmed, self);
  }

  // Never destroy. Hiding is what keeps sessions running with no window on
  // screen, and it is the behavior the container's headless boot relies on.
  return TRUE;
}

}  // namespace

void register_host_lifecycle_channel(FlView* view, GtkWindow* window) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlBinaryMessenger* messenger =
      fl_engine_get_binary_messenger(fl_view_get_engine(view));

  HostLifecycle* self = g_new0(HostLifecycle, 1);
  self->channel = fl_method_channel_new(messenger, "app.afkdev.app_host",
                                        FL_METHOD_CODEC(codec));
  self->window = window;

  g_signal_connect(window, "delete-event", G_CALLBACK(OnDeleteEvent), self);
}
