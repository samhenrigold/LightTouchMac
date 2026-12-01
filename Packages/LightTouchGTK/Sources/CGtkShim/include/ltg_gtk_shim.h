#ifndef LTG_GTK_SHIM_H
#define LTG_GTK_SHIM_H

#ifdef __linux__
#include <adwaita.h>
#include <gtk/gtk.h>
#include <stdint.h>

typedef void (*ltg_activate_cb)(GtkApplication *app, void *user_data);
typedef void (*ltg_clicked_cb)(void *user_data);
typedef void (*ltg_bool_cb)(int value, void *user_data);
typedef void (*ltg_double_cb)(double value, void *user_data);
typedef void (*ltg_str_cb)(const char *value, void *user_data);
typedef void (*ltg_idle_cb)(void *user_data);
typedef int (*ltg_timer_cb)(void *user_data);
/* phase: 0 = down, 1 = move, 2 = up; x, y in widget pixels; w, h = widget size */
typedef void (*ltg_touch_cb)(int phase, double x, double y, double w, double h, void *user_data);
/* down: 1 = pressed, 0 = released */
typedef int (*ltg_key_cb)(unsigned int keyval, unsigned int keycode, unsigned int state, int down, void *user_data);

void ltg_connect_activate(GtkApplication *app, ltg_activate_cb cb, void *user_data);
void ltg_connect_clicked(GtkWidget *button, ltg_clicked_cb cb, void *user_data);
void ltg_connect_switch(GtkWidget *sw, ltg_bool_cb cb, void *user_data);
void ltg_connect_check(GtkWidget *chk, ltg_bool_cb cb, void *user_data);
void ltg_connect_scale(GtkWidget *scale, ltg_double_cb cb, void *user_data);
void ltg_connect_entry_activate(GtkWidget *entry, ltg_str_cb cb, void *user_data);
void ltg_schedule_idle(ltg_idle_cb cb, void *user_data);
unsigned int ltg_add_timer_ms(unsigned int interval_ms, ltg_timer_cb cb, void *user_data);
void ltg_attach_touch(GtkWidget *widget, ltg_touch_cb cb, void *user_data);
void ltg_attach_key(GtkWidget *widget, ltg_key_cb cb, void *user_data);
GtkWidget *ltg_make_picture_from_bgra(const uint8_t *bgra, int width, int height);
void ltg_picture_set_bgra(GtkWidget *picture, const uint8_t *bgra, int width, int height);
void ltg_picture_set_bgra_rotated(GtkWidget *picture, const uint8_t *bgra, int width, int height, int rot_steps);
int ltg_save_bgra_png(const uint8_t *bgra, int width, int height, int rot_steps, const char *path);
void ltg_header_bar_set_title(GtkWidget *bar, const char *title, const char *subtitle);
void ltg_header_bar_pack_start(GtkWidget *bar, GtkWidget *child);
void ltg_header_bar_pack_end(GtkWidget *bar, GtkWidget *child);
void ltg_add_css_class(GtkWidget *widget, const char *cls);
void ltg_remove_css_class(GtkWidget *widget, const char *cls);
void ltg_load_css(const char *css);
void ltg_window_set_content(GtkWidget *win, GtkWidget *content);
void ltg_clipboard_set_text(GtkWidget *widget, const char *text);
void ltg_clipboard_set_bgra(GtkWidget *widget, const uint8_t *bgra, int width, int height);
void ltg_clipboard_read_text(GtkWidget *widget, ltg_str_cb cb, void *user_data);
int ltg_save_widget_png(GtkWidget *widget, const char *path);
void ltg_clear_box(GtkWidget *box);
void ltg_label_set_text(GtkWidget *label, const char *text);
void ltg_label_set_wrap(GtkWidget *label, int wrap);
void ltg_scrolled_set_child(GtkWidget *scrolled, GtkWidget *child);
void ltg_stack_add_named(GtkWidget *stack, GtkWidget *child, const char *name);
void ltg_stack_set_visible(GtkWidget *stack, const char *name);
void ltg_overlay_set_child(GtkWidget *overlay, GtkWidget *child);
void ltg_overlay_add_overlay(GtkWidget *overlay, GtkWidget *child);
void ltg_notebook_append(GtkWidget *nb, GtkWidget *page, GtkWidget *tab_label);
void ltg_switch_set_active(GtkWidget *sw, int active);
void ltg_entry_set_placeholder(GtkWidget *entry, const char *text);
void ltg_range_set_value(GtkWidget *range, double value);
GtkWidget *ltg_picture_from_file(const char *path, int cover);
void ltg_apply_color_scheme(int mode);
GtkWidget *ltg_make_viewport_overlay(void);
void ltg_widget_set_visible(GtkWidget *w, int visible);
void ltg_widget_set_opacity(GtkWidget *w, double opacity);
void ltg_center_device_picture(GtkWidget *pic);

/* Native GTK4 file picker & file drop */
typedef void (*ltg_file_cb)(const char *path, void *user_data);
void ltg_pick_file_open(GtkWidget *anchor, const char *title, ltg_file_cb cb, void *user_data);
void ltg_pick_file_save(GtkWidget *anchor, const char *title, const char *initial_name, ltg_file_cb cb,
                        void *user_data);
void ltg_attach_file_drop(GtkWidget *widget, ltg_file_cb cb, void *user_data);
void ltg_connect_root_close(GtkWidget *widget, ltg_clicked_cb cb, void *user_data);

/* Photorealistic Cairo device stage: gradient.jpeg + per-board bezel PNG + live rotated QEMU screen */
typedef void (*ltg_stage_touch_cb)(int phase, int alt_pinch, double nx, double ny, void *user_data);
GtkWidget *ltg_make_device_stage(void);
void ltg_detach_from_parent(GtkWidget *widget);
void ltg_stage_set_gradient(GtkWidget *stage, const char *path);
void ltg_stage_set_bezel(GtkWidget *stage, const char *path, int img_w, int img_h, int cut_x, int cut_y, int cut_w,
                         int cut_h);
void ltg_stage_set_options(GtkWidget *stage, int show_bezel, int zoom_mode, int show_finger_dots, int show_gradient);
void ltg_stage_set_frame(GtkWidget *stage, const uint8_t *bgra, int width, int height, int rot_steps, int sleeping);
int ltg_stage_capture_bgra(GtkWidget *stage, int include_bezel, uint8_t **out_bgra, int *out_w, int *out_h);
void ltg_free_buffer(void *ptr);
void ltg_stage_attach_touch(GtkWidget *stage, ltg_stage_touch_cb cb, void *user_data);
void ltg_set_app_icon_theme_dir(const char *dir, const char *icon_name);

/* GNOME HIG single-line sidebar rows, borderless rounded-icon app rows, and native search entry */
GtkWidget *ltg_make_vbox(int spacing, int pad_h, int pad_v);
void ltg_box_append(GtkWidget *box, GtkWidget *child);
GtkWidget *ltg_make_sidebar_row(const char *icon_path, const char *symbolic_name, const char *title,
                                const char *tooltip, int selected, int running, ltg_clicked_cb cb, void *user_data);
GtkWidget *ltg_make_app_row(const char *icon_path, const char *title, const char *subtitle, int selected, int dimmed,
                            const char *action_label, int action_enabled, ltg_clicked_cb on_select, void *select_ud,
                            ltg_clicked_cb on_activate, void *activate_ud, ltg_clicked_cb on_action, void *action_ud);
GtkWidget *ltg_make_search_entry(const char *placeholder, const char *initial_text, ltg_str_cb on_changed,
                                 void *changed_ud, ltg_str_cb on_activate, void *activate_ud);
GtkWidget *ltg_make_prep_bar(ltg_clicked_cb on_cancel, void *cancel_ud);
void ltg_update_prep_bar(GtkWidget *box, const char *phase_text, double fraction, int indeterminate, int pulse_now);
#endif

#endif
