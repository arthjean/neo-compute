/* The pixel counts of the Linux eval harness (US-116, US-117, US-123), on
 * the libjpeg-turbo the server is built with: how many pixels of a JPEG
 * screenshot are near a color (the password canary's field and landmark,
 * evals/run.ps1 Test-Leak), and how many are dark below a fraction of its
 * height (bg-visual's code, helpers Evals.Ink.Dark). libjpeg reports errors
 * through longjmp, kept on this side. */
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "jpeglib.h"

struct nc_err {
  struct jpeg_error_mgr pub;
  jmp_buf jump;
};

static void on_error(j_common_ptr cinfo) { longjmp(((struct nc_err *)cinfo->err)->jump, 1); }
static void on_message(j_common_ptr cinfo) { (void)cinfo; }

static int near(const unsigned char *p, const int c[3]) {
  return abs(p[0] - c[0]) < 60 && abs(p[1] - c[1]) < 60 && abs(p[2] - c[2]) < 60;
}

/* Decodes `data` to RGB and counts. `mode` 0: counts[0] pixels near
 * `field`, counts[1] near `landmark` (the first that matches); mode 1:
 * counts[0] pixels whose channels sum under 240 from row `from_y` (a
 * fraction of the height) down. Returns 0, or -1 on a decode error. */
int nc_jpeg_count(const unsigned char *data, size_t len, int mode, const int field[3], const int landmark[3], double from_y,
                  long counts[2], unsigned dims[2]) {
  struct jpeg_decompress_struct cinfo;
  struct nc_err err;
  unsigned char *row = NULL;
  counts[0] = counts[1] = 0;
  cinfo.err = jpeg_std_error(&err.pub);
  err.pub.error_exit = on_error;
  err.pub.output_message = on_message;
  if (setjmp(err.jump)) {
    jpeg_destroy_decompress(&cinfo);
    free(row);
    return -1;
  }
  jpeg_create_decompress(&cinfo);
  jpeg_mem_src(&cinfo, data, (unsigned long)len);
  jpeg_read_header(&cinfo, TRUE);
  cinfo.out_color_space = JCS_RGB;
  jpeg_start_decompress(&cinfo);
  dims[0] = cinfo.output_width;
  dims[1] = cinfo.output_height;
  row = (unsigned char *)malloc((size_t)cinfo.output_width * 3);
  if (!row) longjmp(err.jump, 1);
  unsigned first = (unsigned)(from_y * cinfo.output_height);
  while (cinfo.output_scanline < cinfo.output_height) {
    unsigned y = cinfo.output_scanline;
    JSAMPROW rows[1] = {row};
    jpeg_read_scanlines(&cinfo, rows, 1);
    for (unsigned x = 0; x < cinfo.output_width; x++) {
      const unsigned char *p = row + x * 3;
      if (mode == 0) {
        if (near(p, field))
          counts[0]++;
        else if (near(p, landmark))
          counts[1]++;
      } else if (y >= first && p[0] + p[1] + p[2] < 240) {
        counts[0]++;
      }
    }
  }
  jpeg_finish_decompress(&cinfo);
  jpeg_destroy_decompress(&cinfo);
  free(row);
  return 0;
}
