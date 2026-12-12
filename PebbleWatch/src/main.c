#include <pebble.h>

#define CCT_MIN_K 2700
#define CCT_MAX_K 4000
#define CCT_RANGE_K (CCT_MAX_K - CCT_MIN_K)
#define CCT_DRAG_GAIN_NUM 11
#define CCT_DRAG_GAIN_DEN 10
#define CCT_REPEAT_MS 110
#define GRID_BRIGHTNESS_DRAG_GAIN_PERCENT 135
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum {
  KEY_COMMAND = 0, KEY_VALUE = 1, KEY_RELAY = 2, KEY_CONNECTED = 3,
  KEY_BRIGHTNESS = 4, KEY_KELVIN = 5, KEY_POWER = 6, KEY_WATTS = 7,
  KEY_SESSION = 8, KEY_SUNRISE = 9, KEY_SUNSET = 10,
  KEY_ENERGY_KWH = 11, KEY_ENERGY_COST = 12, KEY_ENERGY_WH = 13,
  KEY_ENERGY_COST_EXACT = 14, KEY_MONTH = 15, KEY_ACTIVITY = 16,
  KEY_SUMMARY = 17, KEY_MESSAGE = 18, KEY_ENERGY_SOURCES = 19,
  KEY_REQUEST = 20, KEY_ACK = 21, KEY_ACK_OK = 22
};

enum {
  CMD_SYNC = 0, CMD_POWER = 1, CMD_BRIGHTER = 2, CMD_DIMMER = 3,
  CMD_WARMER = 4, CMD_COOLER = 5, CMD_SUNRISE = 6, CMD_SUNSET = 7,
  CMD_ENERGY_CURRENT = 8, CMD_ENERGY_PREVIOUS = 9, CMD_ENERGY_NEXT = 10,
  CMD_ACTIVITY = 11, CMD_PRESET_NEXT = 12, CMD_SET_BRIGHTNESS = 13,
  CMD_SET_CCT = 14, CMD_SET_GRID = 15
};

typedef enum { SCREEN_MAIN, SCREEN_GRID, SCREEN_MENU, SCREEN_STATUS, SCREEN_ENERGY, SCREEN_ACTIVITY } Screen;

static Window *s_window;
static TextLayer *s_detail_title, *s_detail_value, *s_detail_cost, *s_detail_cost_exact;
static TextLayer *s_detail_wh, *s_detail_source_title, *s_detail_source, *s_detail_hint;
static MenuLayer *s_menu;
static Layer *s_control_surface;
static GBitmap *s_grid_background;
static AppTimer *s_repeat_timer, *s_back_chord_timer, *s_press_feedback_timer, *s_direction_hold_timer, *s_menu_repeat_timer, *s_select_tap_timer, *s_request_timeout_timer;
static Screen s_screen = SCREEN_MAIN;
static bool s_relay, s_connected, s_power, s_sunrise, s_sunset, s_pending;
static bool s_select_down, s_select_held, s_ignore_select_release, s_touch_controls_enabled;
static bool s_select_power_chord;
static bool s_back_chord_pending;
static bool s_direction_down, s_direction_hold_pending;
static bool s_adjustment_hold_preview;
static bool s_touch_preview_pending;
static bool s_menu_repeat_active, s_touch_subscribed, s_touch_active, s_touch_is_grid;
static bool s_touch_dragged;
static uint8_t s_select_tap_count;
static uint32_t s_select_sequence_start_ms;
static uint8_t s_touch_reenable_count;
static uint32_t s_touch_reenable_start_ms;
static int s_menu_repeat_button, s_touch_axis, s_touch_brightness, s_touch_kelvin;
static int s_touch_start_x, s_touch_start_y, s_touch_start_brightness, s_touch_start_kelvin;
static int s_brightness, s_kelvin, s_watts_value, s_repeat_command, s_repeat_button;
static int s_hold_axis;
static uint32_t s_request_sequence, s_pending_request_id, s_hold_retry_after_ms;
static uint8_t s_hold_final_retry_count;
static int s_pressed_button = -1, s_active_axis;
static bool s_grid_view;
static int s_control_axis;
static int s_preview_brightness, s_preview_kelvin;
static int s_touch_target_brightness, s_touch_target_kelvin;
static uint8_t s_touch_command;
static uint32_t s_touch_request_id;
static char s_row_subtitles[10][100];
static char s_session_text[40] = "—";
static char s_energy_kwh[32] = "—", s_energy_cost[24] = "—";
static char s_energy_wh[40] = "—", s_energy_cost_exact[32] = "—";
static char s_month[40] = "Energy use";
static char s_activity[100] = "No recent changes";
static char s_summary[80] = "Usage loading";
static char s_message[48] = "Connecting to iMac…";
static char s_sources_payload[192];
static char s_source_names[8][24], s_source_kwh[8][12];
static int s_source_count, s_source_index;

enum { PREF_GRID_VIEW = 20, PREF_TOUCH_CONTROLS = 21, PREF_CONTROL_AXIS = 22,
       AXIS_NONE, AXIS_BRIGHTNESS, AXIS_CCT, AXIS_BOTH };

static void send_command(uint8_t command);
static void show_screen(Screen screen);
static void refresh_menu(void);
static void click_config(void *context);
static void touch_handler(const TouchEvent *event, void *context);
static uint32_t send_value_command(uint8_t command, int value, int second_value);
static void flush_touch_preview(void);
static void set_touch_controls_enabled(bool enabled);
static void cancel_adjustment(void);
static void request_timeout(void *context);

static int clamp_int(int value, int min_value, int max_value) {
  return value < min_value ? min_value : value > max_value ? max_value : value;
}

static uint32_t monotonic_ms(void) {
  time_t seconds = 0;
  uint16_t milliseconds = 0;
  time_ms(&seconds, &milliseconds);
  return (uint32_t)seconds * 1000u + milliseconds;
}

static void fill_round_rect(GContext *ctx, GRect rect, int radius, GColor color) {
  if (rect.size.w <= 0 || rect.size.h <= 0) return;
  if (radius > rect.size.w / 2) radius = rect.size.w / 2;
  if (radius > rect.size.h / 2) radius = rect.size.h / 2;
  graphics_context_set_fill_color(ctx, color);
  graphics_fill_rect(ctx, GRect(rect.origin.x + radius, rect.origin.y,
                                rect.size.w - radius * 2, rect.size.h), 0, GCornerNone);
  graphics_fill_rect(ctx, GRect(rect.origin.x, rect.origin.y + radius,
                                rect.size.w, rect.size.h - radius * 2), 0, GCornerNone);
  graphics_fill_circle(ctx, GPoint(rect.origin.x + radius, rect.origin.y + radius), radius);
  graphics_fill_circle(ctx, GPoint(rect.origin.x + rect.size.w - radius - 1, rect.origin.y + radius), radius);
  graphics_fill_circle(ctx, GPoint(rect.origin.x + radius, rect.origin.y + rect.size.h - radius - 1), radius);
  graphics_fill_circle(ctx, GPoint(rect.origin.x + rect.size.w - radius - 1,
                                   rect.origin.y + rect.size.h - radius - 1), radius);
}

static void draw_schedule_tile(GContext *ctx, int x, int y, bool enabled, bool sunrise) {
  GRect tile = GRect(x, y, 17, 15);
  GColor background = enabled ? GColorFromRGB(108, 139, 93) : GColorFromRGB(202, 202, 194);
  GColor mark = enabled ? GColorWhite : GColorFromRGB(105, 109, 101);
  fill_round_rect(ctx, tile, 4, background);
  graphics_context_set_stroke_color(ctx, mark);
  graphics_draw_round_rect(ctx, tile, 4);
  int center = x + tile.size.w / 2;
  int horizon = y + 10;
  graphics_draw_line(ctx, GPoint(x + 4, horizon), GPoint(x + 12, horizon));
  graphics_draw_circle(ctx, GPoint(center, horizon - 2), 2);
  if (sunrise) {
    graphics_draw_line(ctx, GPoint(center, y + 2), GPoint(center, y + 4));
    graphics_draw_line(ctx, GPoint(x + 4, y + 5), GPoint(x + 6, y + 6));
    graphics_draw_line(ctx, GPoint(x + 12, y + 6), GPoint(x + 14, y + 5));
  } else {
    graphics_draw_line(ctx, GPoint(center, y + 12), GPoint(center, y + 14));
    graphics_draw_line(ctx, GPoint(x + 4, y + 11), GPoint(x + 6, y + 12));
    graphics_draw_line(ctx, GPoint(x + 12, y + 12), GPoint(x + 14, y + 11));
  }
}

static void draw_schedule_indicators(GContext *ctx, GRect bounds) {
  int left = (bounds.size.w - 38) / 2;
  draw_schedule_tile(ctx, left, 5, s_sunrise, true);
  draw_schedule_tile(ctx, left + 21, 5, s_sunset, false);
}

static uint8_t mix_channel(int a, int b, int amount) {
  return (uint8_t)((a * (100 - amount) + b * amount) / 100);
}

static GColor dither_color(int red, int green, int blue, int x, int y) {
  // Pebble color displays have a small native palette. Ordered 4×4 dithering
  // uses the screen pixels to blend between palette colors without animation.
  static const uint8_t bayer[4][4] = {
    {0, 8, 2, 10}, {12, 4, 14, 6}, {3, 11, 1, 9}, {15, 7, 13, 5}
  };
  int threshold = bayer[y & 3][x & 3];
  int channels[3] = {red, green, blue};
  int levels[3];
  for (int i = 0; i < 3; i++) {
    int scaled = clamp_int(channels[i], 0, 255) * 3;
    int level = scaled / 255;
    int remainder = scaled % 255;
    if (level < 3 && remainder * 16 > threshold * 255) level++;
    levels[i] = level * 85;
  }
  return GColorFromRGB(levels[0], levels[1], levels[2]);
}

static void rgb_for_kelvin(int kelvin, int brightness, int *red, int *green, int *blue) {
  int blend;
  if (kelvin <= 4500) {
    blend = (kelvin - 2700) * 100 / 1800;
    *red = mix_channel(235, 255, blend);
    *green = mix_channel(155, 245, blend);
    *blue = mix_channel(75, 228, blend);
  } else {
    blend = (kelvin - 4500) * 100 / 2000;
    *red = mix_channel(255, 115, blend);
    *green = mix_channel(245, 174, blend);
    *blue = mix_channel(228, 230, blend);
  }
  *red = *red * brightness / 100;
  *green = *green * brightness / 100;
  *blue = *blue * brightness / 100;
}

static void build_grid_background(GRect bounds) {
  if (s_grid_background) gbitmap_destroy(s_grid_background);
  s_grid_background = gbitmap_create_blank(bounds.size, GBitmapFormat8Bit);
  if (!s_grid_background) return;
  uint8_t *data = gbitmap_get_data(s_grid_background);
  uint16_t stride = gbitmap_get_bytes_per_row(s_grid_background);
  const int columns = 14, rows = 18;
  for (int y = 0; y < bounds.size.h; y++) {
    int row = y * rows / bounds.size.h;
    int level = (rows - 1 - row) * 100 / (rows - 1);
    for (int x = 0; x < bounds.size.w; x++) {
      int column = x * columns / bounds.size.w;
      int temperature = CCT_MIN_K + column * CCT_RANGE_K / (columns - 1);
      int red, green, blue;
      rgb_for_kelvin(temperature, level, &red, &green, &blue);
      data[y * stride + x] = dither_color(red, green, blue, x, y).argb;
    }
  }
}

static void draw_control_surface(Layer *layer, GContext *ctx) {
  GRect bounds = layer_get_bounds(layer);
  int brightness = clamp_int(s_preview_brightness, 0, 100);
  int kelvin = clamp_int(s_preview_kelvin, CCT_MIN_K, CCT_MAX_K);
  int marker_radius = 7;

  if (s_screen == SCREEN_GRID) {
    if (s_grid_background) graphics_draw_bitmap_in_rect(ctx, s_grid_background, bounds);
    int x = (kelvin - CCT_MIN_K) * bounds.size.w / CCT_RANGE_K;
    int y = (100 - brightness) * bounds.size.h / 100;
    x = clamp_int(x, marker_radius + 2, bounds.size.w - marker_radius - 2);
    y = clamp_int(y, marker_radius + 2, bounds.size.h - marker_radius - 2);
    graphics_context_set_stroke_color(ctx, GColorBlack);
    graphics_draw_circle(ctx, GPoint(x, y), marker_radius + 3);
    graphics_context_set_fill_color(ctx, GColorWhite);
    graphics_fill_circle(ctx, GPoint(x, y), marker_radius + 1);
    graphics_context_set_stroke_color(ctx, GColorDarkGray);
    graphics_draw_circle(ctx, GPoint(x, y), marker_radius + 1);
    graphics_context_set_stroke_color(ctx, GColorBlack);
    if (s_control_axis == AXIS_BRIGHTNESS) {
      graphics_draw_line(ctx, GPoint(x - marker_radius - 4, y), GPoint(x - marker_radius - 2, y));
      graphics_draw_line(ctx, GPoint(x + marker_radius + 2, y), GPoint(x + marker_radius + 4, y));
    } else {
      graphics_draw_line(ctx, GPoint(x, y - marker_radius - 4), GPoint(x, y - marker_radius - 2));
      graphics_draw_line(ctx, GPoint(x, y + marker_radius + 2), GPoint(x, y + marker_radius + 4));
    }
    draw_schedule_indicators(ctx, bounds);
    return;
  }

  graphics_context_set_fill_color(ctx, GColorFromRGB(243, 241, 235));
  graphics_fill_rect(ctx, bounds, 0, GCornerNone);
  int top = bounds.size.h / 8;
  int track_height = bounds.size.h * 3 / 4;
  int track_width = bounds.size.w / 3 - 4;
  int left_x = bounds.size.w / 4 - track_width / 2;
  int right_x = bounds.size.w * 3 / 4 - track_width / 2;
  int bright_height = track_height * brightness / 100;
  GRect bright_track = GRect(left_x, top, track_width, track_height);
  GRect cct_track = GRect(right_x, top, track_width, track_height);
  fill_round_rect(ctx, bright_track, 9, GColorWhite);
  for (int y = top + 2; y < top + track_height - 2; y++) {
    for (int x = left_x + 2; x < left_x + track_width - 2; x++) {
      graphics_context_set_stroke_color(ctx, dither_color(224, 224, 224, x, y));
      graphics_draw_pixel(ctx, GPoint(x, y));
    }
  }
  if (bright_height > 0) {
    fill_round_rect(ctx, GRect(left_x, top + track_height - bright_height, track_width, bright_height),
                    9, s_power ? GColorFromRGB(214, 160, 75) : GColorFromRGB(203, 194, 178));
  }
  fill_round_rect(ctx, cct_track, 9, GColorWhite);
  for (int y = top + 2; y < top + track_height - 2; y++) {
    int temperature = CCT_MAX_K - (y - top) * CCT_RANGE_K / track_height;
    int red, green, blue;
    rgb_for_kelvin(temperature, 100, &red, &green, &blue);
    for (int x = right_x + 2; x < right_x + track_width - 2; x++) {
      graphics_context_set_stroke_color(ctx, dither_color(red, green, blue, x, y));
      graphics_draw_pixel(ctx, GPoint(x, y));
    }
  }
  int bright_y = top + track_height - track_height * brightness / 100;
  int cct_y = top + track_height - track_height * (kelvin - CCT_MIN_K) / CCT_RANGE_K;
  bool bright_active = s_active_axis == AXIS_BRIGHTNESS || s_active_axis == AXIS_BOTH ||
    (s_active_axis == AXIS_NONE && s_control_axis == AXIS_BRIGHTNESS);
  bool cct_active = s_active_axis == AXIS_CCT || s_active_axis == AXIS_BOTH ||
    (s_active_axis == AXIS_NONE && s_control_axis == AXIS_CCT);
  graphics_context_set_stroke_color(ctx, bright_active ? GColorBlack : GColorFromRGB(100, 103, 94));
  if (bright_active) graphics_draw_round_rect(ctx, GRect(left_x - 2, top - 2, track_width + 4, track_height + 4), 11);
  graphics_draw_round_rect(ctx, bright_track, 9);
  graphics_context_set_stroke_color(ctx, cct_active ? GColorBlack : GColorFromRGB(100, 103, 94));
  if (cct_active) graphics_draw_round_rect(ctx, GRect(right_x - 2, top - 2, track_width + 4, track_height + 4), 11);
  graphics_draw_round_rect(ctx, cct_track, 9);
  int thumb_height = bright_active || cct_active ? 11 : 9;
  GRect bright_thumb = GRect(left_x - 3, bright_y - thumb_height / 2, track_width + 6, thumb_height);
  GRect cct_thumb = GRect(right_x - 3, cct_y - thumb_height / 2, track_width + 6, thumb_height);
  fill_round_rect(ctx, bright_thumb, thumb_height / 2, bright_active ? GColorFromRGB(190, 195, 184) : GColorWhite);
  fill_round_rect(ctx, cct_thumb, thumb_height / 2, cct_active ? GColorFromRGB(190, 195, 184) : GColorWhite);
  graphics_context_set_stroke_color(ctx, bright_active ? GColorBlack : GColorFromRGB(112, 110, 102));
  graphics_draw_round_rect(ctx, bright_thumb, thumb_height / 2);
  graphics_context_set_stroke_color(ctx, cct_active ? GColorBlack : GColorFromRGB(112, 110, 102));
  graphics_draw_round_rect(ctx, cct_thumb, thumb_height / 2);
  draw_schedule_indicators(ctx, bounds);
}

static void refresh_control_surface(void) {
  if (s_control_surface) layer_mark_dirty(s_control_surface);
}

static void update_grid_touch_position(int x, int y) {
  GRect bounds = layer_get_bounds(window_get_root_layer(s_window));
  s_touch_brightness = clamp_int((bounds.size.h - y) * 100 / bounds.size.h, 0, 100);
  s_touch_kelvin = clamp_int(x * CCT_RANGE_K / bounds.size.w + CCT_MIN_K, CCT_MIN_K, CCT_MAX_K);
  s_preview_brightness = s_touch_brightness;
  s_preview_kelvin = s_touch_kelvin;
  s_touch_preview_pending = true;
  refresh_control_surface();
}

static int translate_grid_brightness(int start, int dy, int height) {
  if (height <= 0) return clamp_int(start, 0, 100);
  return clamp_int(start + dy * GRID_BRIGHTNESS_DRAG_GAIN_PERCENT / height, 0, 100);
}

static void update_touch_translation(int x, int y) {
  GRect bounds = layer_get_bounds(window_get_root_layer(s_window));
  int dx = x - s_touch_start_x;
  int dy = s_touch_start_y - y;
  if (s_touch_is_grid) {
    s_touch_brightness = translate_grid_brightness(s_touch_start_brightness, dy, bounds.size.h);
    int cct_delta = dx * CCT_RANGE_K * CCT_DRAG_GAIN_NUM /
      (bounds.size.w * CCT_DRAG_GAIN_DEN);
    s_touch_kelvin = clamp_int(s_touch_start_kelvin + cct_delta, CCT_MIN_K, CCT_MAX_K);
  } else {
    int track_height = bounds.size.h * 3 / 4;
    if (s_touch_axis == AXIS_BRIGHTNESS) {
      s_touch_brightness = clamp_int(s_touch_start_brightness + dy * 100 / track_height, 0, 100);
    } else {
      int cct_delta = dy * CCT_RANGE_K * CCT_DRAG_GAIN_NUM /
        (track_height * CCT_DRAG_GAIN_DEN);
      s_touch_kelvin = clamp_int(s_touch_start_kelvin + cct_delta, CCT_MIN_K, CCT_MAX_K);
    }
  }
  s_preview_brightness = s_touch_brightness;
  s_preview_kelvin = s_touch_kelvin;
  s_touch_preview_pending = true;
  refresh_control_surface();
}

static void touch_handler(const TouchEvent *event, void *context) {
  if (event->non_navigational) return;
  if (!s_touch_controls_enabled) {
    if (event->type == TouchEvent_Touchdown) {
      s_touch_active = true;
      s_touch_dragged = false;
      s_touch_start_x = event->x;
      s_touch_start_y = event->y;
    } else if (event->type == TouchEvent_PositionUpdate && s_touch_active) {
      int dx = event->x - s_touch_start_x;
      int dy = event->y - s_touch_start_y;
      if (dx * dx + dy * dy >= 9) s_touch_dragged = true;
    } else if (event->type == TouchEvent_Liftoff && s_touch_active) {
      s_touch_active = false;
      if (!s_touch_dragged) {
        uint32_t now = monotonic_ms();
        if (s_touch_reenable_count && now - s_touch_reenable_start_ms > 500) {
          s_touch_reenable_count = 0;
        }
        if (!s_touch_reenable_count) s_touch_reenable_start_ms = now;
        if (++s_touch_reenable_count == 3) {
          s_touch_reenable_count = 0;
          set_touch_controls_enabled(true);
        }
      } else {
        s_touch_reenable_count = 0;
      }
    }
    return;
  }
  if (event->type == TouchEvent_Touchdown) {
    s_touch_active = true;
    s_touch_dragged = false;
    s_touch_is_grid = s_screen == SCREEN_GRID;
    s_touch_brightness = s_preview_brightness;
    s_touch_kelvin = s_preview_kelvin;
    s_touch_start_x = event->x;
    s_touch_start_y = event->y;
    s_touch_start_brightness = s_preview_brightness;
    s_touch_start_kelvin = s_preview_kelvin;
    if (s_screen == SCREEN_MAIN) {
      s_touch_axis = event->x < layer_get_bounds(window_get_root_layer(s_window)).size.w / 2
        ? AXIS_BRIGHTNESS : AXIS_CCT;
      s_active_axis = s_touch_axis;
    } else {
      s_touch_axis = AXIS_BOTH;
      s_active_axis = AXIS_BOTH;
    }
  } else if (event->type == TouchEvent_PositionUpdate && s_touch_active) {
    int dx = event->x - s_touch_start_x;
    int dy = event->y - s_touch_start_y;
    if (s_touch_is_grid && !s_touch_dragged && dx * dx + dy * dy >= 9) {
      s_touch_dragged = true;
    }
    if (!s_touch_is_grid || s_touch_dragged) update_touch_translation(event->x, event->y);
  } else if (event->type == TouchEvent_Liftoff && s_touch_active) {
    if (s_touch_is_grid) {
      if (s_touch_dragged) update_touch_translation(event->x, event->y);
      else update_grid_touch_position(event->x, event->y);
      s_touch_target_brightness = s_touch_brightness;
      s_touch_target_kelvin = s_touch_kelvin;
      s_touch_command = CMD_SET_GRID;
      flush_touch_preview();
    } else {
      update_touch_translation(event->x, event->y);
    }
    if (!s_touch_is_grid && s_touch_axis == AXIS_BRIGHTNESS) {
      s_touch_target_brightness = s_touch_brightness;
      s_touch_target_kelvin = s_kelvin;
      s_touch_command = CMD_SET_BRIGHTNESS;
      flush_touch_preview();
    } else if (!s_touch_is_grid) {
      s_touch_target_brightness = s_brightness;
      s_touch_target_kelvin = s_touch_kelvin;
      s_touch_command = CMD_SET_CCT;
      flush_touch_preview();
    }
    s_touch_active = false;
    s_active_axis = s_control_axis;
    refresh_control_surface();
  }
}

static void configure_touch_for_screen(bool main_screen) {
  // Keep Pebble's synthetic touch-to-button navigation out of every screen.
  // The hidden MenuLayer remains attached to the window, so allowing the system
  // bridge here can turn a home-screen tap into a menu action.
  window_set_touch_bridge_disabled(s_window, true);
  // Stay subscribed on the control screen even when controls are off, so a
  // three-tap gesture can restore them without allowing taps to change values.
  if (main_screen && touch_service_is_enabled()) {
    if (!s_touch_subscribed) {
      touch_service_subscribe(touch_handler, NULL);
      s_touch_subscribed = true;
    }
  } else if (s_touch_subscribed) {
    touch_service_unsubscribe();
    s_touch_subscribed = false;
  }
}

static void preview_command(uint8_t command) {
  if (command == CMD_BRIGHTER) s_brightness = clamp_int(s_brightness + 1, 0, 100);
  else if (command == CMD_DIMMER) s_brightness = clamp_int(s_brightness - 1, 0, 100);
  else if (command == CMD_COOLER) s_kelvin = clamp_int(s_kelvin + 50, CCT_MIN_K, CCT_MAX_K);
  else if (command == CMD_WARMER) s_kelvin = clamp_int(s_kelvin - 50, CCT_MIN_K, CCT_MAX_K);
  if (!s_adjustment_hold_preview) s_preview_brightness = s_brightness;
  s_preview_kelvin = s_kelvin;
  refresh_control_surface();
}

static bool preview_brightness_step(uint8_t command) {
  int delta = command == CMD_BRIGHTER ? 1 : -1;
  int current = s_preview_brightness;
  int step = current <= 5 ? 1 : current <= 20 ? 2 : 5;
  if (delta < 0 && current > 5 && current - step < 5) step = current - 5;
  delta *= step;
  int next = clamp_int(s_preview_brightness + delta, 0, 100);
  if (next == s_preview_brightness) return false;
  s_preview_brightness = next;
  refresh_control_surface();
  return true;
}

static bool preview_cct_step(uint8_t command) {
  int delta = command == CMD_COOLER ? 50 : -50;
  int next = clamp_int(s_preview_kelvin + delta, CCT_MIN_K, CCT_MAX_K);
  if (next == s_preview_kelvin) return false;
  s_preview_kelvin = next;
  refresh_control_surface();
  return true;
}

static bool preview_adjustment_step(uint8_t command) {
  return command == CMD_BRIGHTER || command == CMD_DIMMER
    ? preview_brightness_step(command) : preview_cct_step(command);
}

static void clear_press_feedback(void *context) {
  s_press_feedback_timer = NULL;
  s_pressed_button = -1;
  s_active_axis = AXIS_NONE;
  refresh_control_surface();
}

static void show_press_feedback(int button) {
  if (s_press_feedback_timer) {
    app_timer_cancel(s_press_feedback_timer);
    s_press_feedback_timer = NULL;
  }
  s_pressed_button = button;
  refresh_control_surface();
}

static void release_press_feedback(int button) {
  if (s_pressed_button != button) return;
  if (s_press_feedback_timer) app_timer_cancel(s_press_feedback_timer);
  s_press_feedback_timer = app_timer_register(180, clear_press_feedback, NULL);
}

static void copy_tuple(char *target, size_t size, const Tuple *tuple, const char *fallback) {
  snprintf(target, size, "%s", tuple && tuple->type == TUPLE_CSTRING ? tuple->value->cstring : fallback);
}

static void copy_int(int *target, const Tuple *tuple) {
  if (!tuple) return;
  *target = tuple->type == TUPLE_UINT ? (int)tuple->value->uint32 : tuple->value->int32;
}

static void parse_energy_sources(const char *encoded) {
  char copy[sizeof(s_sources_payload)];
  snprintf(copy, sizeof(copy), "%s", encoded ? encoded : "");
  s_source_count = 0;
  s_source_index = 0;
  for (char *part = strtok(copy, ";"); part && s_source_count < 8;
       part = strtok(NULL, ";")) {
    char *separator = strchr(part, '|');
    if (!separator) continue;
    *separator = '\0';
    snprintf(s_source_names[s_source_count], sizeof(s_source_names[s_source_count]), "%s", part);
    snprintf(s_source_kwh[s_source_count], sizeof(s_source_kwh[s_source_count]), "%s", separator + 1);
    s_source_count++;
  }
}

static void update_main(void) {
  if (!s_adjustment_hold_preview && !s_touch_preview_pending) {
    s_preview_brightness = s_brightness;
    s_preview_kelvin = s_kelvin;
  }
  refresh_control_surface();
}

static void update_details(void) {
  if (s_screen == SCREEN_STATUS) {
    static char state[48], watts[24], schedules[48];
    text_layer_set_text(s_detail_title, "LIGHT STATUS");
    snprintf(state, sizeof(state), "%d%% · %d K", s_brightness, s_kelvin);
    snprintf(watts, sizeof(watts), "%d W", s_watts_value);
    snprintf(schedules, sizeof(schedules), "Rise %s · Sunset %s", s_sunrise ? "ON" : "OFF", s_sunset ? "ON" : "OFF");
    text_layer_set_text(s_detail_value, state);
    text_layer_set_text(s_detail_cost, watts);
    text_layer_set_text(s_detail_cost_exact, s_session_text);
    text_layer_set_text(s_detail_wh, s_connected ? "Connected through iMac" : "Light connection unavailable");
    text_layer_set_text(s_detail_source_title, "SCHEDULES");
    text_layer_set_text(s_detail_source, schedules);
    text_layer_set_text(s_detail_hint, "Back: settings");
  } else if (s_screen == SCREEN_ENERGY) {
    text_layer_set_text(s_detail_title, s_month);
    text_layer_set_text(s_detail_value, s_energy_kwh);
    text_layer_set_text(s_detail_cost, s_energy_cost);
    text_layer_set_text(s_detail_cost_exact, s_energy_cost_exact);
    text_layer_set_text(s_detail_wh, s_energy_wh);
    if (s_source_count > 0) {
      static char source_title[48], source_text[48];
      snprintf(source_title, sizeof(source_title), "ENERGY BY SOURCE · %d/%d", s_source_index + 1, s_source_count);
      snprintf(source_text, sizeof(source_text), "%s · %s kWh", s_source_names[s_source_index], s_source_kwh[s_source_index]);
      text_layer_set_text(s_detail_source_title, source_title);
      text_layer_set_text(s_detail_source, source_text);
    } else {
      text_layer_set_text(s_detail_source_title, "ENERGY BY SOURCE");
      text_layer_set_text(s_detail_source, "No source records");
    }
    text_layer_set_text(s_detail_hint, "Up/Down: month · Select: next source\nBack: settings");
  } else if (s_screen == SCREEN_ACTIVITY) {
    text_layer_set_text(s_detail_title, "LAST LIGHT CHANGE");
    text_layer_set_text(s_detail_value, s_activity);
    text_layer_set_text(s_detail_cost, "");
    text_layer_set_text(s_detail_cost_exact, "");
    text_layer_set_text(s_detail_wh, s_message);
    text_layer_set_text(s_detail_source_title, "");
    text_layer_set_text(s_detail_source, "");
    text_layer_set_text(s_detail_hint, "Select / Back: settings");
  }
}

enum { MENU_ROW_COUNT = 5 };

static uint16_t menu_rows(MenuLayer *menu, uint16_t section, void *context) {
  return MENU_ROW_COUNT;
}

static void draw_menu_row(GContext *ctx, const Layer *cell, MenuIndex *index,
                          void *context) {
  const char *titles[] = {"Energy use", "Log", "Touch controls", "Sunrise", "Sunset"};
  menu_cell_basic_draw(ctx, cell, titles[index->row], s_row_subtitles[index->row], NULL);
}

static void toggle_view_mode(void) {
  s_grid_view = !s_grid_view;
  persist_write_bool(PREF_GRID_VIEW, s_grid_view);
  show_screen(s_grid_view ? SCREEN_GRID : SCREEN_MAIN);
}

static void toggle_control_axis(void) {
  static const uint32_t color_mode_tap[] = {40};
  static const uint32_t brightness_mode_tap[] = {40, 50, 40};
  s_control_axis = s_control_axis == AXIS_BRIGHTNESS ? AXIS_CCT : AXIS_BRIGHTNESS;
  persist_write_int(PREF_CONTROL_AXIS, s_control_axis);
  s_active_axis = s_control_axis;
  VibePattern pattern = {
    .durations = s_control_axis == AXIS_CCT ? color_mode_tap : brightness_mode_tap,
    .num_segments = s_control_axis == AXIS_CCT ? 1 : 3
  };
  vibes_enqueue_custom_pattern(pattern);
  refresh_control_surface();
}

static void set_touch_controls_enabled(bool enabled) {
  s_touch_controls_enabled = enabled;
  s_touch_reenable_count = 0;
  persist_write_bool(PREF_TOUCH_CONTROLS, enabled);
  app_touch_navigation_enable(false);
  configure_touch_for_screen(s_screen == SCREEN_MAIN || s_screen == SCREEN_GRID);
  refresh_menu();
}

static void select_menu_row(MenuLayer *menu, MenuIndex *index, void *context) {
  switch (index->row) {
    case 0: show_screen(SCREEN_ENERGY); send_command(CMD_ENERGY_CURRENT); break;
    case 1: show_screen(SCREEN_ACTIVITY); send_command(CMD_ACTIVITY); break;
    case 2: set_touch_controls_enabled(!s_touch_controls_enabled); break;
    case 3: send_command(CMD_SUNRISE); break;
    case 4: send_command(CMD_SUNSET); break;
  }
}

static void refresh_menu(void) {
  snprintf(s_row_subtitles[0], sizeof(s_row_subtitles[0]), "%s", s_summary);
  snprintf(s_row_subtitles[1], sizeof(s_row_subtitles[1]), "%s", s_activity);
  snprintf(s_row_subtitles[2], sizeof(s_row_subtitles[2]), "%s", s_touch_controls_enabled ? "On" : "Off");
  snprintf(s_row_subtitles[3], sizeof(s_row_subtitles[3]), "%s", s_sunrise ? "On" : "Off");
  snprintf(s_row_subtitles[4], sizeof(s_row_subtitles[4]), "%s", s_sunset ? "On" : "Off");
  if (s_menu) menu_layer_reload_data(s_menu);
}

static void show_screen(Screen screen) {
  bool main_screen = screen == SCREEN_MAIN || screen == SCREEN_GRID;
  if (!main_screen) {
    if (s_select_tap_timer) { app_timer_cancel(s_select_tap_timer); s_select_tap_timer = NULL; }
    s_select_tap_count = 0;
    s_touch_reenable_count = 0;
    cancel_adjustment();
    if (s_direction_hold_timer) { app_timer_cancel(s_direction_hold_timer); s_direction_hold_timer = NULL; }
    s_direction_hold_pending = false;
    s_direction_down = false;
    s_repeat_command = 0;
    s_adjustment_hold_preview = false;
  }
  s_touch_active = false;
  s_screen = screen;
  bool menu = screen == SCREEN_MENU;
  bool detail = screen == SCREEN_STATUS || screen == SCREEN_ENERGY || screen == SCREEN_ACTIVITY;
  Layer *root = window_get_root_layer(s_window);
  configure_touch_for_screen(main_screen);
  if (!menu && s_menu_repeat_timer) {
    app_timer_cancel(s_menu_repeat_timer);
    s_menu_repeat_timer = NULL;
    s_menu_repeat_active = false;
  }
  if (s_control_surface) {
    layer_set_hidden(s_control_surface, !main_screen);
    if (main_screen) refresh_control_surface();
  }
  if (main_screen && !s_adjustment_hold_preview) {
    s_preview_brightness = s_brightness;
    s_preview_kelvin = s_kelvin;
  }
  if (menu && !s_menu) {
    GRect menu_bounds = layer_get_bounds(root);
    s_menu = menu_layer_create(menu_bounds);
    MenuLayerCallbacks callbacks = {.get_num_rows = menu_rows, .draw_row = draw_menu_row,
                                    .select_click = select_menu_row};
    menu_layer_set_callbacks(s_menu, NULL, callbacks);
    menu_layer_set_normal_colors(s_menu, GColorFromRGB(255, 254, 250), GColorFromRGB(36, 41, 35));
    menu_layer_set_highlight_colors(s_menu, GColorFromRGB(108, 139, 93), GColorWhite);
    layer_add_child(root, menu_layer_get_layer(s_menu));
  }
  if (s_menu) {
    layer_set_hidden(menu_layer_get_layer(s_menu), !menu);
  }
  window_set_click_config_provider(s_window, click_config);
  Layer *detail_layers[] = {text_layer_get_layer(s_detail_title), text_layer_get_layer(s_detail_value),
    text_layer_get_layer(s_detail_cost), text_layer_get_layer(s_detail_cost_exact),
    text_layer_get_layer(s_detail_wh), text_layer_get_layer(s_detail_source_title),
    text_layer_get_layer(s_detail_source), text_layer_get_layer(s_detail_hint)};
  for (unsigned i = 0; i < sizeof(detail_layers) / sizeof(detail_layers[0]); i++) layer_set_hidden(detail_layers[i], !detail);
  if (menu) refresh_menu();
  if (detail) update_details();
}

static void send_command(uint8_t command) {
  if (s_pending) return;
  DictionaryIterator *iter = NULL;
  if (app_message_outbox_begin(&iter) != APP_MSG_OK || !iter) {
    snprintf(s_message, sizeof(s_message), "Phone bridge unavailable");
    update_main(); refresh_menu(); return;
  }
  dict_write_uint8(iter, KEY_COMMAND, command);
  uint32_t request_id = ++s_request_sequence;
  dict_write_uint32(iter, KEY_REQUEST, request_id);
  if (app_message_outbox_send() == APP_MSG_OK) {
    s_pending = true;
    s_pending_request_id = request_id;
    if (s_request_timeout_timer) app_timer_cancel(s_request_timeout_timer);
    s_request_timeout_timer = app_timer_register(8000, request_timeout, NULL);
  }
  else {
    snprintf(s_message, sizeof(s_message), "Send failed · retry");
    update_main(); refresh_menu();
  }
}

static uint32_t send_value_command(uint8_t command, int value, int second_value) {
  if (s_pending) return 0;
  DictionaryIterator *iter = NULL;
  if (app_message_outbox_begin(&iter) != APP_MSG_OK || !iter) {
    snprintf(s_message, sizeof(s_message), "Phone bridge unavailable");
    update_main(); refresh_menu(); return 0;
  }
  dict_write_uint8(iter, KEY_COMMAND, command);
  uint32_t request_id = ++s_request_sequence;
  dict_write_uint32(iter, KEY_REQUEST, request_id);
  if (command == CMD_SET_BRIGHTNESS || command == CMD_SET_CCT) {
    dict_write_int32(iter, KEY_VALUE, value);
  } else if (command == CMD_SET_GRID) {
    dict_write_uint8(iter, KEY_BRIGHTNESS, (uint8_t)value);
    dict_write_int32(iter, KEY_KELVIN, second_value);
  }
  if (app_message_outbox_send() == APP_MSG_OK) {
    s_pending = true;
    s_pending_request_id = request_id;
    if (s_request_timeout_timer) app_timer_cancel(s_request_timeout_timer);
    s_request_timeout_timer = app_timer_register(8000, request_timeout, NULL);
    return request_id;
  }
  else {
    snprintf(s_message, sizeof(s_message), "Send failed · retry");
    update_main(); refresh_menu();
    return 0;
  }
}

static void flush_touch_preview(void) {
  if (!s_touch_preview_pending || s_pending) return;
  uint8_t command = s_touch_command;
  int value = command == CMD_SET_CCT ? s_touch_target_kelvin : s_touch_target_brightness;
  int second = command == CMD_SET_GRID ? s_touch_target_kelvin : 0;
  uint32_t request_id = send_value_command(command, value, second);
  if (request_id) s_touch_request_id = request_id;
}

static void repeat_adjustment(void *data) {
  s_repeat_timer = NULL;
  if (!s_direction_down || !s_repeat_command ||
      (s_screen != SCREEN_MAIN && s_screen != SCREEN_GRID)) {
    cancel_adjustment();
    return;
  }
  bool advanced = preview_adjustment_step(s_repeat_command);
  uint32_t now = monotonic_ms();
  if (advanced && !s_pending && (int32_t)(now - s_hold_retry_after_ms) >= 0) {
    send_value_command(s_hold_axis == AXIS_BRIGHTNESS ? CMD_SET_BRIGHTNESS : CMD_SET_CCT,
                       s_hold_axis == AXIS_BRIGHTNESS ? s_preview_brightness : s_preview_kelvin, 0);
  }
  s_repeat_timer = app_timer_register(s_hold_axis == AXIS_BRIGHTNESS ? 50 : CCT_REPEAT_MS, repeat_adjustment, NULL);
}

static void cancel_adjustment(void) {
  s_direction_down = false;
  s_repeat_command = 0;
  if (s_repeat_timer) { app_timer_cancel(s_repeat_timer); s_repeat_timer = NULL; }
}

static void begin_adjustment(int button, int command) {
  cancel_adjustment();
  s_direction_down = true;
  s_repeat_button = button;
  s_repeat_command = command;
  s_hold_axis = s_control_axis;
  s_hold_retry_after_ms = 0;
  s_hold_final_retry_count = 0;
  send_value_command(s_hold_axis == AXIS_BRIGHTNESS ? CMD_SET_BRIGHTNESS : CMD_SET_CCT,
                     s_hold_axis == AXIS_BRIGHTNESS ? s_preview_brightness : s_preview_kelvin, 0);
  s_repeat_timer = app_timer_register(s_hold_axis == AXIS_BRIGHTNESS ? 50 : CCT_REPEAT_MS, repeat_adjustment, NULL);
}

static int hold_axis_value(void) {
  return s_hold_axis == AXIS_BRIGHTNESS ? s_brightness : s_kelvin;
}

static int hold_preview_value(void) {
  return s_hold_axis == AXIS_BRIGHTNESS ? s_preview_brightness : s_preview_kelvin;
}

static void send_hold_target(void) {
  send_value_command(s_hold_axis == AXIS_BRIGHTNESS ? CMD_SET_BRIGHTNESS : CMD_SET_CCT,
                     hold_preview_value(), 0);
}

static void reconcile_adjustment_hold(bool state_available) {
  if (!s_adjustment_hold_preview) return;
  if (!state_available || !s_relay || !s_connected) {
    s_adjustment_hold_preview = false;
    cancel_adjustment();
    update_main();
    return;
  }
  if (hold_axis_value() == hold_preview_value()) {
    if (!s_direction_down && !s_pending) {
      s_adjustment_hold_preview = false;
      update_main();
    }
    return;
  }
  if (!s_pending) {
    send_hold_target();
    if (!s_pending && !s_direction_down) {
      s_adjustment_hold_preview = false;
      update_main();
    }
  }
}

static void retry_or_finish_adjustment_hold(void) {
  if (!s_adjustment_hold_preview || s_direction_down) return;
  if (s_relay && s_connected && s_hold_final_retry_count < 3) {
    s_hold_final_retry_count++;
    send_hold_target();
    if (s_pending) return;
  }
  s_adjustment_hold_preview = false;
  update_main();
}

static void request_timeout(void *context) {
  s_request_timeout_timer = NULL;
  if (!s_pending) return;
  s_pending = false;
  s_pending_request_id = 0;
  if (s_touch_preview_pending && s_touch_request_id) {
    s_touch_preview_pending = false;
    s_touch_request_id = 0;
  }
  snprintf(s_message, sizeof(s_message), "Light response timed out");
  if (s_adjustment_hold_preview && s_direction_down) {
    s_hold_retry_after_ms = monotonic_ms() + 250;
  } else {
    retry_or_finish_adjustment_hold();
  }
  update_main();
}

static void select_held_timer(ClickRecognizerRef recognizer, void *context) {
  if (!s_select_down || (s_screen != SCREEN_MAIN && s_screen != SCREEN_GRID)) return;
  if (s_select_tap_timer) { app_timer_cancel(s_select_tap_timer); s_select_tap_timer = NULL; }
  s_select_tap_count = 0;
  s_select_held = true;
  s_ignore_select_release = true;
  s_active_axis = AXIS_BOTH;
  refresh_control_surface();
  show_press_feedback(BUTTON_ID_SELECT);
  show_screen(SCREEN_MENU);
}

static void resolve_select_taps(void *context) {
  s_select_tap_timer = NULL;
  uint8_t count = s_select_tap_count;
  s_select_tap_count = 0;
  if (s_screen != SCREEN_MAIN && s_screen != SCREEN_GRID) return;
  if (count == 1) toggle_control_axis();
  else if (count == 2) toggle_view_mode();
  else if (count >= 3) set_touch_controls_enabled(!s_touch_controls_enabled);
}

static void exit_application(void) {
  if (s_select_tap_timer) { app_timer_cancel(s_select_tap_timer); s_select_tap_timer = NULL; }
  s_select_tap_count = 0;
  if (s_back_chord_timer) { app_timer_cancel(s_back_chord_timer); s_back_chord_timer = NULL; }
  s_back_chord_pending = false;
  window_stack_pop_all(true);
}

static void clear_back_chord(void *data) {
  s_back_chord_timer = NULL;
  if (s_back_chord_pending) exit_application();
  s_back_chord_pending = false;
}

static int adjustment_command_for_button(int axis, int button) {
  if (axis == AXIS_BRIGHTNESS) return button == BUTTON_ID_UP ? CMD_BRIGHTER : CMD_DIMMER;
  return button == BUTTON_ID_UP ? CMD_COOLER : CMD_WARMER;
}

static void begin_held_adjustment(void *context) {
  s_direction_hold_timer = NULL;
  if (!s_direction_hold_pending || !s_direction_down) return;
  s_direction_hold_pending = false;
  s_active_axis = s_control_axis;
  s_hold_axis = s_control_axis;
  int command = adjustment_command_for_button(s_hold_axis, s_repeat_button);
  s_adjustment_hold_preview = true;
  if (s_hold_axis == AXIS_BRIGHTNESS) s_preview_brightness = s_brightness;
  else s_preview_kelvin = s_kelvin;
  preview_adjustment_step(command);
  begin_adjustment(s_repeat_button, command);
}

static void direction_down(ClickRecognizerRef recognizer, void *context) {
  int button = click_recognizer_get_button_id(recognizer);
  if (s_screen != SCREEN_MAIN && s_screen != SCREEN_GRID) return;
  if (s_select_down) return;
  if (s_back_chord_pending) {
    if (s_back_chord_timer) { app_timer_cancel(s_back_chord_timer); s_back_chord_timer = NULL; }
    s_back_chord_pending = false;
    s_active_axis = AXIS_BOTH;
    s_direction_down = true;
    s_repeat_command = 0;
    s_repeat_button = button;
    show_press_feedback(button);
    send_command(button == BUTTON_ID_UP ? CMD_SUNRISE : CMD_SUNSET);
    return;
  }
  s_active_axis = s_control_axis;
  s_direction_down = true;
  s_direction_hold_pending = true;
  s_repeat_button = button;
  show_press_feedback(button);
  s_direction_hold_timer = app_timer_register(150, begin_held_adjustment, NULL);
}

static void direction_up(ClickRecognizerRef recognizer, void *context) {
  int button = click_recognizer_get_button_id(recognizer);
  if (s_direction_hold_pending && s_repeat_button == button) {
    if (s_direction_hold_timer) { app_timer_cancel(s_direction_hold_timer); s_direction_hold_timer = NULL; }
    s_direction_hold_pending = false;
    int command = adjustment_command_for_button(s_control_axis, button);
    preview_command(command);
    send_command(command);
    s_direction_down = false;
  }
  if (s_repeat_button == button) cancel_adjustment();
  if (s_adjustment_hold_preview && !s_direction_down) reconcile_adjustment_hold(true);
  release_press_feedback(button);
}

static void select_down(ClickRecognizerRef recognizer, void *context) {
  if (s_screen != SCREEN_MAIN && s_screen != SCREEN_GRID) return;
  if (s_back_chord_pending) {
    if (s_back_chord_timer) { app_timer_cancel(s_back_chord_timer); s_back_chord_timer = NULL; }
    s_back_chord_pending = false;
    s_select_power_chord = true;
  }
  if (s_select_tap_timer) { app_timer_cancel(s_select_tap_timer); s_select_tap_timer = NULL; }
  s_active_axis = AXIS_BOTH;
  s_select_down = true;
  s_select_held = false;
  show_press_feedback(BUTTON_ID_SELECT);
}

static void select_up(ClickRecognizerRef recognizer, void *context) {
  release_press_feedback(BUTTON_ID_SELECT);
  if (s_ignore_select_release) {
    s_ignore_select_release = false;
    s_select_down = false;
    s_select_held = false;
    return;
  }
  if (!s_select_down) return;
  s_select_down = false;
  s_select_held = false;
  if (s_select_power_chord) {
    s_select_power_chord = false;
    s_select_tap_count = 0;
    send_command(CMD_POWER);
    return;
  }
  if (s_screen != SCREEN_MAIN && s_screen != SCREEN_GRID) return;
  uint32_t now = monotonic_ms();
  if (s_select_tap_count && now - s_select_sequence_start_ms > 500) {
    resolve_select_taps(NULL);
  }
  if (!s_select_tap_count) s_select_sequence_start_ms = now;
  if (s_select_tap_count < 3) s_select_tap_count++;
  if (s_select_tap_count == 3) {
    s_select_tap_count = 0;
    set_touch_controls_enabled(!s_touch_controls_enabled);
    return;
  }
  uint32_t elapsed = now - s_select_sequence_start_ms;
  uint32_t remaining = elapsed < 500 ? 500 - elapsed : 1;
  s_select_tap_timer = app_timer_register(remaining, resolve_select_taps, NULL);
}

static void back_click(ClickRecognizerRef recognizer, void *context) {
  if (s_screen == SCREEN_MAIN || s_screen == SCREEN_GRID) {
    if (s_select_down) {
      s_select_power_chord = true;
      return;
    }
    if (s_select_tap_count == 1 && monotonic_ms() - s_select_sequence_start_ms <= 500) {
      if (s_select_tap_timer) { app_timer_cancel(s_select_tap_timer); s_select_tap_timer = NULL; }
      s_select_tap_count = 0;
      send_command(CMD_POWER);
      return;
    }
    s_back_chord_pending = true;
    if (s_back_chord_timer) app_timer_cancel(s_back_chord_timer);
    s_back_chord_timer = app_timer_register(450, clear_back_chord, NULL);
    return;
  }
  if (s_screen == SCREEN_MENU) show_screen(s_grid_view ? SCREEN_GRID : SCREEN_MAIN);
  else show_screen(SCREEN_MENU);
}
static void move_menu_selection(bool up) {
  if (!s_menu) return;
  MenuIndex index = menu_layer_get_selected_index(s_menu);
  if (index.section != 0 || index.row >= MENU_ROW_COUNT) {
    index = MenuIndex(0, index.row < MENU_ROW_COUNT ? index.row : MENU_ROW_COUNT - 1);
  }
  if (up) {
    if (index.row > 0) index.row--;
  } else if (index.row + 1 < MENU_ROW_COUNT) {
    index.row++;
  }
  // Keep the selected row visible as the list moves past the screen edge.
  menu_layer_set_selected_index(s_menu, index, MenuRowAlignCenter, true);
}

static void menu_up(ClickRecognizerRef recognizer, void *context) {
  if (s_screen == SCREEN_MENU) move_menu_selection(true);
  else if (s_screen == SCREEN_ENERGY) send_command(CMD_ENERGY_PREVIOUS);
}
static void menu_down(ClickRecognizerRef recognizer, void *context) {
  if (s_screen == SCREEN_MENU) move_menu_selection(false);
  else if (s_screen == SCREEN_ENERGY) send_command(CMD_ENERGY_NEXT);
}

static void repeat_menu_scroll(void *context) {
  s_menu_repeat_timer = NULL;
  if (!s_menu_repeat_active || s_screen != SCREEN_MENU) return;
  move_menu_selection(s_menu_repeat_button == BUTTON_ID_UP);
  s_menu_repeat_timer = app_timer_register(130, repeat_menu_scroll, NULL);
}

static void start_menu_scroll(int button) {
  if (s_menu_repeat_timer) app_timer_cancel(s_menu_repeat_timer);
  s_menu_repeat_active = true;
  s_menu_repeat_button = button;
  move_menu_selection(button == BUTTON_ID_UP);
  s_menu_repeat_timer = app_timer_register(350, repeat_menu_scroll, NULL);
}

static void menu_select(ClickRecognizerRef recognizer, void *context) {
  if (!s_menu) return;
  MenuIndex index = menu_layer_get_selected_index(s_menu);
  if (index.section != 0 || index.row >= MENU_ROW_COUNT) {
    index = MenuIndex(0, MENU_ROW_COUNT - 1);
    menu_layer_set_selected_index(s_menu, index, MenuRowAlignCenter, true);
  }
  select_menu_row(s_menu, &index, NULL);
}

static void energy_select(ClickRecognizerRef recognizer, void *context) {
  if (s_source_count == 0) return;
  s_source_index = (s_source_index + 1) % s_source_count;
  update_details();
}

static void navigation_down(ClickRecognizerRef recognizer, void *context) {
  int button = click_recognizer_get_button_id(recognizer);
  show_press_feedback(button);
  if (s_screen == SCREEN_MENU && (button == BUTTON_ID_UP || button == BUTTON_ID_DOWN)) {
    start_menu_scroll(button);
  }
}

static void navigation_up(ClickRecognizerRef recognizer, void *context) {
  int button = click_recognizer_get_button_id(recognizer);
  release_press_feedback(button);
  if (button == BUTTON_ID_SELECT && s_ignore_select_release) {
    s_ignore_select_release = false;
    return;
  }
  if (s_menu_repeat_active && button == s_menu_repeat_button) {
    if (s_menu_repeat_timer) { app_timer_cancel(s_menu_repeat_timer); s_menu_repeat_timer = NULL; }
    s_menu_repeat_active = false;
    return;
  }
  if (button == BUTTON_ID_SELECT) {
    if (s_screen == SCREEN_ENERGY) energy_select(recognizer, context);
    else if (s_screen == SCREEN_ACTIVITY) back_click(recognizer, context);
    else menu_select(recognizer, context);
  } else if (button == BUTTON_ID_UP) menu_up(recognizer, context);
  else if (button == BUTTON_ID_DOWN) menu_down(recognizer, context);
}

static void click_config(void *context) {
  window_single_click_subscribe(BUTTON_ID_BACK, back_click);
  if (s_screen == SCREEN_MAIN || s_screen == SCREEN_GRID) {
    window_raw_click_subscribe(BUTTON_ID_UP, direction_down, direction_up, NULL);
    window_raw_click_subscribe(BUTTON_ID_DOWN, direction_down, direction_up, NULL);
    window_raw_click_subscribe(BUTTON_ID_SELECT, select_down, select_up, NULL);
    window_long_click_subscribe(BUTTON_ID_SELECT, 500, select_held_timer, NULL);
  } else if (s_screen == SCREEN_MENU) {
    window_raw_click_subscribe(BUTTON_ID_UP, navigation_down, navigation_up, NULL);
    window_raw_click_subscribe(BUTTON_ID_DOWN, navigation_down, navigation_up, NULL);
    window_raw_click_subscribe(BUTTON_ID_SELECT, navigation_down, navigation_up, NULL);
  } else {
    window_raw_click_subscribe(BUTTON_ID_SELECT, navigation_down, navigation_up, NULL);
    window_raw_click_subscribe(BUTTON_ID_UP, navigation_down, navigation_up, NULL);
    window_raw_click_subscribe(BUTTON_ID_DOWN, navigation_down, navigation_up, NULL);
  }
}

static void inbox_received(DictionaryIterator *iter, void *context) {
  Tuple *tuple;
  bool matched_ack = false;
  bool ack_ok = false;
  Tuple *ack = dict_find(iter, KEY_ACK);
  if (ack && s_pending && ack->value->uint32 == s_pending_request_id) {
    Tuple *ok = dict_find(iter, KEY_ACK_OK);
    matched_ack = true;
    ack_ok = ok && ok->value->uint32 != 0;
    s_pending = false;
    s_pending_request_id = 0;
    if (s_request_timeout_timer) { app_timer_cancel(s_request_timeout_timer); s_request_timeout_timer = NULL; }
  }
  if ((tuple = dict_find(iter, KEY_RELAY))) s_relay = tuple->value->uint8 != 0;
  if ((tuple = dict_find(iter, KEY_CONNECTED))) s_connected = tuple->value->uint8 != 0;
  copy_int(&s_brightness, dict_find(iter, KEY_BRIGHTNESS));
  copy_int(&s_kelvin, dict_find(iter, KEY_KELVIN));
  copy_int(&s_watts_value, dict_find(iter, KEY_WATTS));
  if ((tuple = dict_find(iter, KEY_POWER))) s_power = tuple->value->uint8 != 0;
  if ((tuple = dict_find(iter, KEY_SUNRISE))) s_sunrise = tuple->value->uint8 != 0;
  if ((tuple = dict_find(iter, KEY_SUNSET))) s_sunset = tuple->value->uint8 != 0;
  copy_tuple(s_session_text, sizeof(s_session_text), dict_find(iter, KEY_SESSION), "—");
  copy_tuple(s_energy_kwh, sizeof(s_energy_kwh), dict_find(iter, KEY_ENERGY_KWH), s_energy_kwh);
  copy_tuple(s_energy_cost, sizeof(s_energy_cost), dict_find(iter, KEY_ENERGY_COST), s_energy_cost);
  copy_tuple(s_energy_wh, sizeof(s_energy_wh), dict_find(iter, KEY_ENERGY_WH), s_energy_wh);
  copy_tuple(s_energy_cost_exact, sizeof(s_energy_cost_exact), dict_find(iter, KEY_ENERGY_COST_EXACT), s_energy_cost_exact);
  copy_tuple(s_month, sizeof(s_month), dict_find(iter, KEY_MONTH), s_month);
  copy_tuple(s_activity, sizeof(s_activity), dict_find(iter, KEY_ACTIVITY), s_activity);
  copy_tuple(s_summary, sizeof(s_summary), dict_find(iter, KEY_SUMMARY), s_summary);
  copy_tuple(s_message, sizeof(s_message), dict_find(iter, KEY_MESSAGE), "Ready");
  if (dict_find(iter, KEY_ENERGY_SOURCES)) {
    copy_tuple(s_sources_payload, sizeof(s_sources_payload), dict_find(iter, KEY_ENERGY_SOURCES), "");
    parse_energy_sources(s_sources_payload);
  }
  if (matched_ack && s_touch_preview_pending) {
    if (ack_ok && ack->value->uint32 == s_touch_request_id) {
      s_touch_preview_pending = false;
      s_touch_request_id = 0;
    } else if (!ack_ok && ack->value->uint32 == s_touch_request_id) {
      s_touch_preview_pending = false;
      s_touch_request_id = 0;
      s_preview_brightness = s_brightness;
      s_preview_kelvin = s_kelvin;
    } else if (ack_ok && !s_touch_request_id) {
      flush_touch_preview();
    }
  }
  update_main(); refresh_menu(); update_details();
  if (matched_ack && s_adjustment_hold_preview) {
    if (ack_ok) {
      s_hold_final_retry_count = 0;
      s_hold_retry_after_ms = 0;
      reconcile_adjustment_hold(true);
    } else if (s_direction_down) {
      s_hold_retry_after_ms = monotonic_ms() + 250;
    } else {
      retry_or_finish_adjustment_hold();
    }
  }
}

static void inbox_dropped(AppMessageResult reason, void *context) {
  s_pending = false; s_pending_request_id = 0; s_relay = false; s_connected = false;
  if (s_request_timeout_timer) { app_timer_cancel(s_request_timeout_timer); s_request_timeout_timer = NULL; }
  if (s_adjustment_hold_preview && s_direction_down) s_hold_retry_after_ms = monotonic_ms() + 250;
  else retry_or_finish_adjustment_hold();
  snprintf(s_message, sizeof(s_message), "No reply from phone");
  update_main(); refresh_menu(); update_details();
}

static void outbox_failed(DictionaryIterator *iter, AppMessageResult reason, void *context) {
  s_pending = false; s_pending_request_id = 0;
  if (s_request_timeout_timer) { app_timer_cancel(s_request_timeout_timer); s_request_timeout_timer = NULL; }
  if (s_adjustment_hold_preview && s_direction_down) s_hold_retry_after_ms = monotonic_ms() + 250;
  else retry_or_finish_adjustment_hold();
  snprintf(s_message, sizeof(s_message), "Phone app not ready");
  update_main(); refresh_menu();
}

static void add_text(Layer *root, TextLayer **layer, GRect rect, const char *font,
                    GTextAlignment alignment, GColor color) {
  *layer = text_layer_create(rect);
  text_layer_set_background_color(*layer, GColorClear);
  text_layer_set_text_color(*layer, color);
  text_layer_set_font(*layer, fonts_get_system_font(font));
  text_layer_set_text_alignment(*layer, alignment);
  layer_add_child(root, text_layer_get_layer(*layer));
}

static void window_load(Window *window) {
  Layer *root = window_get_root_layer(window);
  GRect b = layer_get_bounds(root);
  GColor page = GColorFromRGB(243, 241, 235);
  GColor muted = GColorFromRGB(103, 108, 99);
  window_set_background_color(window, page);
  GColor ink = GColorFromRGB(36, 41, 35);
  add_text(root, &s_detail_title, GRect(10, 10, b.size.w - 20, 22), FONT_KEY_GOTHIC_18_BOLD, GTextAlignmentLeft, ink);
  add_text(root, &s_detail_value, GRect(10, 45, b.size.w - 20, 42), FONT_KEY_GOTHIC_28_BOLD, GTextAlignmentLeft, ink);
  add_text(root, &s_detail_cost, GRect(10, 87, b.size.w - 20, 23), FONT_KEY_GOTHIC_18_BOLD, GTextAlignmentLeft, ink);
  add_text(root, &s_detail_cost_exact, GRect(10, 110, b.size.w - 20, 18), FONT_KEY_GOTHIC_14, GTextAlignmentLeft, muted);
  add_text(root, &s_detail_wh, GRect(10, 128, b.size.w - 20, 18), FONT_KEY_GOTHIC_14, GTextAlignmentLeft, muted);
  add_text(root, &s_detail_source_title, GRect(10, 148, b.size.w - 20, 16), FONT_KEY_GOTHIC_14_BOLD, GTextAlignmentLeft, GColorFromRGB(108, 139, 93));
  add_text(root, &s_detail_source, GRect(10, 164, b.size.w - 20, 22), FONT_KEY_GOTHIC_14_BOLD, GTextAlignmentLeft, GColorFromRGB(36, 41, 35));
  add_text(root, &s_detail_hint, GRect(10, b.size.h - 38, b.size.w - 20, 36), FONT_KEY_GOTHIC_14, GTextAlignmentLeft, muted);
  s_control_surface = layer_create(layer_get_bounds(root));
  layer_set_update_proc(s_control_surface, draw_control_surface);
  layer_add_child(root, s_control_surface);
  build_grid_background(layer_get_bounds(s_control_surface));
  s_preview_brightness = s_brightness;
  s_preview_kelvin = s_kelvin;
  show_screen(s_grid_view ? SCREEN_GRID : SCREEN_MAIN);
  send_command(CMD_SYNC);
}

static void window_unload(Window *window) {
  cancel_adjustment();
  s_touch_reenable_count = 0;
  if (s_request_timeout_timer) { app_timer_cancel(s_request_timeout_timer); s_request_timeout_timer = NULL; }
  if (s_select_tap_timer) { app_timer_cancel(s_select_tap_timer); s_select_tap_timer = NULL; }
  s_select_tap_count = 0;
  if (s_menu_repeat_timer) { app_timer_cancel(s_menu_repeat_timer); s_menu_repeat_timer = NULL; }
  s_menu_repeat_active = false;
  if (s_touch_subscribed) { touch_service_unsubscribe(); s_touch_subscribed = false; }
  if (s_back_chord_timer) { app_timer_cancel(s_back_chord_timer); s_back_chord_timer = NULL; }
  if (s_direction_hold_timer) { app_timer_cancel(s_direction_hold_timer); s_direction_hold_timer = NULL; }
  if (s_press_feedback_timer) { app_timer_cancel(s_press_feedback_timer); s_press_feedback_timer = NULL; }
  if (s_menu) { menu_layer_destroy(s_menu); s_menu = NULL; }
  if (s_control_surface) { layer_destroy(s_control_surface); s_control_surface = NULL; }
  if (s_grid_background) { gbitmap_destroy(s_grid_background); s_grid_background = NULL; }
  TextLayer *layers[] = {s_detail_title, s_detail_value, s_detail_cost, s_detail_cost_exact, s_detail_wh,
    s_detail_source_title, s_detail_source, s_detail_hint};
  for (unsigned i = 0; i < sizeof(layers) / sizeof(layers[0]); i++) text_layer_destroy(layers[i]);
}

static void init(void) {
  s_grid_view = persist_exists(PREF_GRID_VIEW) && persist_read_bool(PREF_GRID_VIEW);
  s_touch_controls_enabled = !persist_exists(PREF_TOUCH_CONTROLS) || persist_read_bool(PREF_TOUCH_CONTROLS);
  s_control_axis = persist_exists(PREF_CONTROL_AXIS) &&
    persist_read_int(PREF_CONTROL_AXIS) == AXIS_BRIGHTNESS ? AXIS_BRIGHTNESS : AXIS_CCT;
  s_active_axis = s_control_axis;
  app_touch_navigation_enable(false);
  s_window = window_create();
  window_set_window_handlers(s_window, (WindowHandlers){.load = window_load, .unload = window_unload});
  window_set_click_config_provider(s_window, click_config);
  app_message_register_inbox_received(inbox_received);
  app_message_register_inbox_dropped(inbox_dropped);
  app_message_register_outbox_failed(outbox_failed);
  app_message_open(1024, 128);
  window_stack_push(s_window, true);
}

static void deinit(void) { window_destroy(s_window); }
int main(void) { init(); app_event_loop(); deinit(); }
