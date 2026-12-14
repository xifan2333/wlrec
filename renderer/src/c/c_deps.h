#ifndef WLREC_RENDER_C_DEPS_H
#define WLREC_RENDER_C_DEPS_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <gbm.h>

// Must follow <GLES3/gl3.h> so GL_APIENTRY and base GL types are defined.
#include <GLES2/gl2ext.h>

#include <drm/drm_fourcc.h>
#include <va/va.h>
#include <va/va_drm.h>
#include <va/va_drmcommon.h>

#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_vaapi.h>
#include <libavutil/opt.h>

#include <fontconfig/fontconfig.h>
#include <ft2build.h>
#include FT_FREETYPE_H

#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>

#endif // WLREC_RENDER_C_DEPS_H
