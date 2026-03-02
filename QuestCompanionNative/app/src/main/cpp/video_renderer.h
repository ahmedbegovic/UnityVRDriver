#pragma once

/// Renders the decoded video texture (side-by-side stereo) into OpenXR
/// swapchain framebuffers. Each eye gets the appropriate half of the SBS frame.

#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>

class VideoRenderer {
public:
    VideoRenderer();
    ~VideoRenderer();

    /// Initialize shaders and geometry. Must be called on the GL thread.
    bool init();

    /// Release GL resources.
    void destroy();

    /// Render one eye view of the SBS video texture into the given framebuffer.
    /// eye: 0=left, 1=right
    /// video_texture: GL_TEXTURE_EXTERNAL_OES from decoder
    /// framebuffer: OpenXR swapchain image FBO
    /// viewport_w, viewport_h: swapchain image dimensions
    void render_eye(int eye, GLuint video_texture, GLuint framebuffer,
                    int viewport_w, int viewport_h);

    /// Render a solid color (for testing OpenXR without video).
    void render_solid(float r, float g, float b, GLuint framebuffer,
                      int viewport_w, int viewport_h);

private:
    GLuint program_ = 0;
    GLuint vao_ = 0;
    GLuint vbo_ = 0;
    GLint u_eye_ = -1;
    GLint u_texture_ = -1;
};
