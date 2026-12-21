//
//  input_injection_linux.cc
//  Flutter Host - Linux
//
//  Handles input injection via X11/XTest APIs on Linux.
//  Registered as a method channel handler for "app.afkdev.input_injection".
//

#include "input_injection_linux.h"

#include <X11/Xlib.h>
#include <X11/extensions/XTest.h>
#include <X11/keysym.h>

#include <algorithm>
#include <cmath>
#include <cstdio>

namespace {

// Helper since std::clamp requires C++17
template<typename T>
T Clamp(T value, T min_val, T max_val) {
  return std::max(min_val, std::min(value, max_val));
}

// X11 display connection (kept open for performance)
Display* g_display = nullptr;
int g_screen = 0;
int g_screen_width = 1920;
int g_screen_height = 1080;

// Scroll accumulator for smooth scrolling
const double kScrollStepThreshold = 160.0;
const int kMaxScrollStepsPerEvent = 6;
double g_vertical_scroll_remainder = 0;
double g_horizontal_scroll_remainder = 0;

// Initialize X11 connection
bool InitializeX11() {
  if (g_display != nullptr) {
    return true;
  }

  g_display = XOpenDisplay(nullptr);
  if (g_display == nullptr) {
    fprintf(stderr, "[InputInjection] Failed to open X11 display\n");
    return false;
  }

  g_screen = DefaultScreen(g_display);
  g_screen_width = DisplayWidth(g_display, g_screen);
  g_screen_height = DisplayHeight(g_display, g_screen);

  fprintf(stderr, "[InputInjection] X11 initialized: %dx%d\n", 
          g_screen_width, g_screen_height);
  return true;
}

// Convert normalized coordinates (0-1) to screen pixels
void NormalizedToPixels(double x, double y, int* px, int* py) {
  *px = static_cast<int>(Clamp(x, 0.0, 1.0) * g_screen_width);
  *py = static_cast<int>(Clamp(y, 0.0, 1.0) * g_screen_height);
}

// Convert button index (0=left, 1=right, 2=middle) to X11 button code
unsigned int ToX11Button(int button_index) {
  switch (button_index) {
    case 0: return Button1;  // Left
    case 1: return Button3;  // Right
    case 2: return Button2;  // Middle
    default: return Button1;
  }
}

// Calculate scroll steps from accumulated delta
int ConsumeScrollSteps(double delta, bool vertical) {
  double& remainder = vertical ? g_vertical_scroll_remainder 
                               : g_horizontal_scroll_remainder;
  double accumulated = remainder + delta;
  
  int steps = static_cast<int>(std::abs(accumulated) / kScrollStepThreshold);
  if (steps == 0) {
    remainder = accumulated;
    return 0;
  }
  
  int clamped_steps = std::min(steps, kMaxScrollStepsPerEvent);
  double consumed = clamped_steps * kScrollStepThreshold;
  double sign = accumulated >= 0 ? 1.0 : -1.0;
  remainder = sign * (std::abs(accumulated) - consumed);
  
  return static_cast<int>(sign) * clamped_steps;
}

// === Mouse Operations ===

bool HandleMouseMove(double x, double y) {
  if (!InitializeX11()) return false;
  
  int px, py;
  NormalizedToPixels(x, y, &px, &py);
  
  XTestFakeMotionEvent(g_display, g_screen, px, py, CurrentTime);
  XFlush(g_display);
  
  return true;
}

bool HandleMouseDown(double x, double y, int button) {
  if (!InitializeX11()) return false;
  
  // Move to position first
  HandleMouseMove(x, y);
  
  // Press button
  unsigned int x_button = ToX11Button(button);
  XTestFakeButtonEvent(g_display, x_button, True, CurrentTime);
  XFlush(g_display);
  
  return true;
}

bool HandleMouseUp(double x, double y, int button) {
  if (!InitializeX11()) return false;
  
  // Move to position first
  HandleMouseMove(x, y);
  
  // Release button
  unsigned int x_button = ToX11Button(button);
  XTestFakeButtonEvent(g_display, x_button, False, CurrentTime);
  XFlush(g_display);
  
  return true;
}

bool HandleDoubleClick(double x, double y) {
  if (!InitializeX11()) return false;
  
  // Move to position
  HandleMouseMove(x, y);
  
  // First click
  XTestFakeButtonEvent(g_display, Button1, True, CurrentTime);
  XTestFakeButtonEvent(g_display, Button1, False, CurrentTime);
  
  // Second click
  XTestFakeButtonEvent(g_display, Button1, True, CurrentTime);
  XTestFakeButtonEvent(g_display, Button1, False, CurrentTime);
  
  XFlush(g_display);
  return true;
}

bool HandleScroll(double x, double y, double delta_x, double delta_y) {
  if (!InitializeX11()) return false;
  
  // Move to position first
  HandleMouseMove(x, y);
  
  // Vertical scroll (Button4 = up, Button5 = down)
  int vertical_steps = ConsumeScrollSteps(delta_y, true);
  if (vertical_steps != 0) {
    unsigned int button = vertical_steps > 0 ? Button4 : Button5;
    for (int i = 0; i < std::abs(vertical_steps); i++) {
      XTestFakeButtonEvent(g_display, button, True, CurrentTime);
      XTestFakeButtonEvent(g_display, button, False, CurrentTime);
    }
  }
  
  // Horizontal scroll (Button6 = left, Button7 = right)
  int horizontal_steps = ConsumeScrollSteps(delta_x, false);
  if (horizontal_steps != 0) {
    unsigned int button = horizontal_steps > 0 ? 7 : 6;  // 6=left, 7=right
    for (int i = 0; i < std::abs(horizontal_steps); i++) {
      XTestFakeButtonEvent(g_display, button, True, CurrentTime);
      XTestFakeButtonEvent(g_display, button, False, CurrentTime);
    }
  }
  
  XFlush(g_display);
  return true;
}

// === Keyboard Operations ===

// Check if character needs shift modifier on a US keyboard layout.
bool NeedsShift(int char_code) {
  // Uppercase letters
  if (char_code >= 'A' && char_code <= 'Z') return true;

  // Shifted punctuation
  const char* shifted = "~!@#$%^&*()_+{}|:\"<>?";
  for (const char* p = shifted; *p; p++) {
    if (*p == char_code) return true;
  }

  return false;
}

// Map shifted ASCII characters to their base (unshifted) key.
int BaseKeysymForChar(int char_code) {
  // Uppercase letters use lowercase key with Shift.
  if (char_code >= 'A' && char_code <= 'Z') return char_code + 32;

  switch (char_code) {
    case '~': return '`';
    case '!': return '1';
    case '@': return '2';
    case '#': return '3';
    case '$': return '4';
    case '%': return '5';
    case '^': return '6';
    case '&': return '7';
    case '*': return '8';
    case '(': return '9';
    case ')': return '0';
    case '_': return '-';
    case '+': return '=';
    case '{': return '[';
    case '}': return ']';
    case '|': return '\\';
    case ':': return ';';
    case '"': return '\'';
    case '<': return ',';
    case '>': return '.';
    case '?': return '/';
    default: return char_code;
  }
}

bool HandleKeyDown(int keysym) {
  if (!InitializeX11()) return false;
  
  KeyCode keycode = XKeysymToKeycode(g_display, keysym);
  if (keycode == 0) {
    fprintf(stderr, "[InputInjection] No keycode for keysym: 0x%x\n", keysym);
    return false;
  }
  
  XTestFakeKeyEvent(g_display, keycode, True, CurrentTime);
  XFlush(g_display);
  
  return true;
}

bool HandleKeyUp(int keysym) {
  if (!InitializeX11()) return false;
  
  KeyCode keycode = XKeysymToKeycode(g_display, keysym);
  if (keycode == 0) {
    fprintf(stderr, "[InputInjection] No keycode for keysym: 0x%x\n", keysym);
    return false;
  }
  
  XTestFakeKeyEvent(g_display, keycode, False, CurrentTime);
  XFlush(g_display);
  
  return true;
}

bool HandleKeyPress(int keysym, const char* character) {
  if (!InitializeX11()) return false;

  int char_code = keysym;
  if (character != nullptr && character[0] != '\0' && character[1] == '\0') {
    char_code = static_cast<unsigned char>(character[0]);
  }

  // For printable ASCII, convert shifted chars to base key + Shift.
  bool needs_shift = false;
  int keysym_to_press = keysym;
  if (char_code >= 0x20 && char_code <= 0x7E) {
    needs_shift = NeedsShift(char_code);
    keysym_to_press = BaseKeysymForChar(char_code);
  }

  KeyCode keycode = XKeysymToKeycode(g_display, keysym_to_press);
  if (keycode == 0) {
    fprintf(stderr, "[InputInjection] No keycode for keysym: 0x%x\n", keysym_to_press);
    return false;
  }

  KeyCode shift_keycode = XKeysymToKeycode(g_display, XK_Shift_L);

  if (needs_shift && shift_keycode != 0) {
    XTestFakeKeyEvent(g_display, shift_keycode, True, CurrentTime);
  }

  XTestFakeKeyEvent(g_display, keycode, True, CurrentTime);
  XTestFakeKeyEvent(g_display, keycode, False, CurrentTime);

  if (needs_shift && shift_keycode != 0) {
    XTestFakeKeyEvent(g_display, shift_keycode, False, CurrentTime);
  }

  XFlush(g_display);
  return true;
}

bool HandlePasteText(const char* text) {
  if (!InitializeX11()) return false;
  if (text == nullptr || text[0] == '\0') return true;
  
  KeyCode shift_keycode = XKeysymToKeycode(g_display, XK_Shift_L);
  
  // Type each character
  for (const char* p = text; *p; p++) {
    unsigned char c = static_cast<unsigned char>(*p);
    KeySym keysym = 0;
    
    // Map character to keysym
    if (c == ' ') {
      keysym = XK_space;
    } else if (c == '\n') {
      keysym = XK_Return;
    } else if (c == '\t') {
      keysym = XK_Tab;
    } else if (c >= 0x20 && c <= 0x7E) {
      // Printable ASCII uses base (unshifted) key + optional Shift.
      keysym = BaseKeysymForChar(c);
    } else {
      // Skip non-ASCII for now
      continue;
    }
    
    KeyCode keycode = XKeysymToKeycode(g_display, keysym);
    if (keycode == 0) continue;
    
    bool needs_shift = NeedsShift(c);
    
    if (needs_shift) {
      XTestFakeKeyEvent(g_display, shift_keycode, True, CurrentTime);
    }
    
    XTestFakeKeyEvent(g_display, keycode, True, CurrentTime);
    XTestFakeKeyEvent(g_display, keycode, False, CurrentTime);
    
    if (needs_shift) {
      XTestFakeKeyEvent(g_display, shift_keycode, False, CurrentTime);
    }
  }
  
  XFlush(g_display);
  return true;
}

// === Method Channel Handler ===

// Helper to get double from FlValue
double GetDouble(FlValue* value) {
  if (fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
    return fl_value_get_float(value);
  } else if (fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
    return static_cast<double>(fl_value_get_int(value));
  }
  return 0.0;
}

// Helper to get int from FlValue
int64_t GetInt(FlValue* value) {
  if (fl_value_get_type(value) == FL_VALUE_TYPE_INT) {
    return fl_value_get_int(value);
  } else if (fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) {
    return static_cast<int64_t>(fl_value_get_float(value));
  }
  return 0;
}

void HandleMethodCall(FlMethodChannel* channel,
                      FlMethodCall* method_call,
                      gpointer user_data) {
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);
  
  g_autoptr(FlMethodResponse) response = nullptr;
  
  if (strcmp(method, "mouseMove") == 0) {
    FlValue* x_val = fl_value_lookup_string(args, "x");
    FlValue* y_val = fl_value_lookup_string(args, "y");
    if (x_val && y_val) {
      bool success = HandleMouseMove(GetDouble(x_val), GetDouble(y_val));
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "mouseMove requires x, y", nullptr));
    }
  } else if (strcmp(method, "mouseDown") == 0) {
    FlValue* x_val = fl_value_lookup_string(args, "x");
    FlValue* y_val = fl_value_lookup_string(args, "y");
    FlValue* button_val = fl_value_lookup_string(args, "button");
    if (x_val && y_val && button_val) {
      bool success = HandleMouseDown(
          GetDouble(x_val), GetDouble(y_val), GetInt(button_val));
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "mouseDown requires x, y, button", nullptr));
    }
  } else if (strcmp(method, "mouseUp") == 0) {
    FlValue* x_val = fl_value_lookup_string(args, "x");
    FlValue* y_val = fl_value_lookup_string(args, "y");
    FlValue* button_val = fl_value_lookup_string(args, "button");
    if (x_val && y_val && button_val) {
      bool success = HandleMouseUp(
          GetDouble(x_val), GetDouble(y_val), GetInt(button_val));
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "mouseUp requires x, y, button", nullptr));
    }
  } else if (strcmp(method, "doubleClick") == 0) {
    FlValue* x_val = fl_value_lookup_string(args, "x");
    FlValue* y_val = fl_value_lookup_string(args, "y");
    if (x_val && y_val) {
      bool success = HandleDoubleClick(GetDouble(x_val), GetDouble(y_val));
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "doubleClick requires x, y", nullptr));
    }
  } else if (strcmp(method, "scroll") == 0) {
    FlValue* x_val = fl_value_lookup_string(args, "x");
    FlValue* y_val = fl_value_lookup_string(args, "y");
    FlValue* delta_x_val = fl_value_lookup_string(args, "deltaX");
    FlValue* delta_y_val = fl_value_lookup_string(args, "deltaY");
    if (x_val && y_val && delta_x_val && delta_y_val) {
      bool success = HandleScroll(
          GetDouble(x_val), GetDouble(y_val),
          GetDouble(delta_x_val), GetDouble(delta_y_val));
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "scroll requires x, y, deltaX, deltaY", nullptr));
    }
  } else if (strcmp(method, "keyDown") == 0) {
    FlValue* keycode_val = fl_value_lookup_string(args, "keyCode");
    if (keycode_val) {
      bool success = HandleKeyDown(GetInt(keycode_val));
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "keyDown requires keyCode", nullptr));
    }
  } else if (strcmp(method, "keyUp") == 0) {
    FlValue* keycode_val = fl_value_lookup_string(args, "keyCode");
    if (keycode_val) {
      bool success = HandleKeyUp(GetInt(keycode_val));
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "keyUp requires keyCode", nullptr));
    }
  } else if (strcmp(method, "keyPress") == 0) {
    FlValue* keycode_val = fl_value_lookup_string(args, "keyCode");
    FlValue* character_val = fl_value_lookup_string(args, "character");
    const char* character = nullptr;
    if (character_val && fl_value_get_type(character_val) == FL_VALUE_TYPE_STRING) {
      character = fl_value_get_string(character_val);
    }

    if (keycode_val) {
      bool success = HandleKeyPress(GetInt(keycode_val), character);
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "keyPress requires keyCode", nullptr));
    }
  } else if (strcmp(method, "pasteText") == 0) {
    FlValue* text_val = fl_value_lookup_string(args, "text");
    if (text_val && fl_value_get_type(text_val) == FL_VALUE_TYPE_STRING) {
      bool success = HandlePasteText(fl_value_get_string(text_val));
      response = FL_METHOD_RESPONSE(
          fl_method_success_response_new(fl_value_new_bool(success)));
    } else {
      response = FL_METHOD_RESPONSE(
          fl_method_error_response_new("INVALID_ARGS", "pasteText requires text", nullptr));
    }
  } else if (strcmp(method, "checkAccessibility") == 0) {
    // Linux doesn't require special accessibility permissions for XTest
    response = FL_METHOD_RESPONSE(
        fl_method_success_response_new(fl_value_new_bool(true)));
  } else if (strcmp(method, "requestAccessibility") == 0) {
    // No-op on Linux
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  
  fl_method_call_respond(method_call, response, nullptr);
}

}  // namespace

void register_input_injection_channel(FlView* view) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(
      fl_view_get_engine(view));
  
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      messenger,
      "app.afkdev.input_injection",
      FL_METHOD_CODEC(codec));
  
  fl_method_channel_set_method_call_handler(
      channel,
      HandleMethodCall,
      nullptr,
      nullptr);
  
  // Keep the channel alive by preventing auto-release
  g_object_ref(channel);
  
  fprintf(stderr, "[InputInjection] Method channel registered\n");
}
