//
//  host_lifecycle_linux.h
//  Flutter Host - Linux
//
//  Routes the window's close button through Dart's close notice.
//  Native half of the "app.afkdev.app_host" lifecycle subset.
//

#ifndef HOST_LIFECYCLE_LINUX_H_
#define HOST_LIFECYCLE_LINUX_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Take over the window's delete-event and answer it over the view's engine.
// Call once, after the view exists: the question has nowhere to go until then.
void register_host_lifecycle_channel(FlView* view, GtkWindow* window);

#endif  // HOST_LIFECYCLE_LINUX_H_
