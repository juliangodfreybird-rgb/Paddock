/*
 * Paddock: DXMT compatibility table for Wine's Mac driver (winemac.so).
 *
 * Appended to dlls/winemac.drv/window.c when Paddock builds its own winemac.so.
 *
 * DXMT (src/winemetal/unix/winemetal_unix.c) attaches D3D11 swapchains to a
 * window by looking up a `macdrv_functions` table with dlsym(RTLD_DEFAULT). If
 * that is absent it falls back to individually exported functions, but then
 * reads `struct macdrv_win_data` with an older layout:
 *
 *     { HWND hwnd; cocoa_window; cocoa_view; client_cocoa_view; }
 *
 * Wine 11 reorganised the struct to { hwnd; cocoa_window; client_view; rects... },
 * so DXMT's 4th pointer lands inside `rects` and Metal view creation fails
 * ("Failed to create metal view ..."), crashing games at swapchain creation.
 *
 * This table hands DXMT a small heap copy in the layout it expects; the real
 * record's lock is released before returning.
 */
#include <stdlib.h>

/* Layout DXMT reads (first four pointers). DXMT never writes to it. */
struct paddock_dxmt_win_data
{
    HWND hwnd;
    void *cocoa_window;
    void *cocoa_view;
    void *client_cocoa_view;
};

/* Returned instead of NULL: DXMT v0.80 dereferences the record without a NULL check.
 * With a NULL view, paddock_dxmt_create_metal_view returns NULL and DXMT fails the
 * swapchain cleanly. Never freed. */
static struct paddock_dxmt_win_data paddock_dxmt_empty;

static struct paddock_dxmt_win_data *paddock_dxmt_get_win_data(HWND hwnd)
{
    struct macdrv_win_data *data = get_win_data(hwnd);
    struct paddock_dxmt_win_data *compat;
    struct client_surface *created = NULL, *extra = NULL;

    /* Wine 11 only creates a window's client view when OpenGL/Vulkan asks for a
     * "client surface"; DXMT never does, so the view is NULL. Create one the same
     * way the Vulkan path does, once per window; the window record owns it and
     * macdrv_DestroyWindow releases it (see data->dxmt_surface in macdrv.h). */
    if (data && !data->client_view && !data->dxmt_surface)
    {
        release_win_data(data);
        created = macdrv_CreateClientSurface(hwnd, 0, FALSE);
        data = get_win_data(hwnd);
        if (data && created && !data->dxmt_surface) data->dxmt_surface = created;
        else extra = created;   /* window gone, or another thread won the race */
    }

    if (!data)
    {
        if (extra) client_surface_release(extra);
        return &paddock_dxmt_empty;
    }
    /* DXMT presents straight to Metal and never calls the client surface's present(),
     * so tell window_surface flushes (surface.c) not to hide this view. */
    if (data->client_view)
    {
        data->dxmt_client_view = 1;
        paddock_dxmt_sync_view_frame(data);
    }
    compat = calloc(1, sizeof(*compat));
    if (compat)
    {
        compat->hwnd = data->hwnd;
        compat->cocoa_window = data->cocoa_window;
        compat->cocoa_view = data->client_view;
        compat->client_cocoa_view = data->client_view;
    }
    /* Do not hold the window lock while DXMT makes synchronous Cocoa calls. The view
     * stays alive while the window exists (owned by data->dxmt_surface / the window). */
    release_win_data(data);
    if (extra) client_surface_release(extra);
    return compat ? compat : &paddock_dxmt_empty;
}

/* Keep a DXMT client view the size/position of the window's client area. Wine only
 * refreshes client surfaces that OpenGL/Vulkan registered (use_window_client_surface,
 * internal to win32u), so ours would otherwise keep its creation-time frame. Called
 * from macdrv_WindowPosChanged (see macdrv.h) and when DXMT first takes the view.
 * The Cocoa content view covers the visible rect, so the frame is client - visible. */
void paddock_dxmt_sync_view_frame(struct macdrv_win_data *data)
{
    RECT rect;

    if (!data || !data->dxmt_client_view || !data->client_view) return;
    rect = data->rects.client;
    OffsetRect(&rect, -data->rects.visible.left, -data->rects.visible.top);
    macdrv_set_view_frame(data->client_view, cgrect_from_rect(rect));
}

static void paddock_dxmt_release_win_data(struct paddock_dxmt_win_data *compat)
{
    if (compat && compat != &paddock_dxmt_empty) free(compat);
}

static void *paddock_dxmt_create_metal_view(void *view, void *device)
{
    if (!view) return NULL;
    return macdrv_view_create_metal_view(view, device);
}

/* Field order must match DXMT's `struct macdrv_functions_t`. Entries DXMT does
 * not call are left NULL. */
struct paddock_macdrv_functions
{
    void *macdrv_init_display_devices;
    void *get_win_data;
    void *release_win_data;
    void *macdrv_get_cocoa_window;
    void *macdrv_create_metal_device;
    void *macdrv_release_metal_device;
    void *macdrv_view_create_metal_view;
    void *macdrv_view_get_metal_layer;
    void *macdrv_view_release_metal_view;
    void *on_main_thread;
};

__attribute__((visibility("default"), used))
const struct paddock_macdrv_functions macdrv_functions =
{
    NULL,
    (void *)paddock_dxmt_get_win_data,
    (void *)paddock_dxmt_release_win_data,
    NULL,
    NULL,
    NULL,
    (void *)paddock_dxmt_create_metal_view,
    (void *)macdrv_view_get_metal_layer,
    (void *)macdrv_view_release_metal_view,
    NULL,
};
