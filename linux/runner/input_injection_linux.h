//
//  input_injection_linux.h
//  Flutter Host - Linux
//
//  Handles input injection via X11/XTest APIs on Linux.
//  Registered as a method channel handler for "app.afkdev.input_injection".
//

#ifndef INPUT_INJECTION_LINUX_H_
#define INPUT_INJECTION_LINUX_H_

#include <flutter_linux/flutter_linux.h>

// Register the input injection method channel with the Flutter view.
void register_input_injection_channel(FlView* view);

#endif  // INPUT_INJECTION_LINUX_H_
