/* The parts of libpipewire GNOME's ScreenCast reader uses (US-097),
 * translated by translate-c from the pinned headers; the library itself is
 * loaded with dlopen (decision 0014, P7). The inline functions of these
 * headers (pw_core_get_registry, the spa_pod builder) become Zig functions
 * of the translated module: no symbol of them is linked. */
#include <pipewire/core.h>
#include <pipewire/context.h>
#include <pipewire/keys.h>
#include <pipewire/properties.h>
#include <pipewire/stream.h>
#include <pipewire/thread-loop.h>
#include <spa/buffer/buffer.h>
#include <spa/buffer/meta.h>
#include <spa/param/buffers.h>
#include <spa/param/format.h>
#include <spa/param/param.h>
#include <spa/param/video/raw.h>
#include <spa/pod/builder.h>
#include <spa/utils/dict.h>

/* pw_init and pw_deinit are declared by pipewire.h, which needs the
 * version.h meson generates. */
void pw_init(int *argc, char **argv[]);
