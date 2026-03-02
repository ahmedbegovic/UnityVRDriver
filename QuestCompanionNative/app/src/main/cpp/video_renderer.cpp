#include "video_renderer.h"
#include "log.h"
#include <cstring>

static const char* kVertexShader = R"(#version 300 es
out vec2 v_texcoord;
void main() {
    // Generate a fullscreen triangle using vertex ID
    float x = float((gl_VertexID & 1) << 2) - 1.0;
    float y = float((gl_VertexID & 2) << 1) - 1.0;
    v_texcoord = vec2((x + 1.0) * 0.5, (y + 1.0) * 0.5);
    gl_Position = vec4(x, y, 0.0, 1.0);
}
)";

static const char* kFragmentShader = R"(#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision mediump float;
uniform samplerExternalOES u_texture;
uniform int u_eye; // 0=left, 1=right
in vec2 v_texcoord;
out vec4 frag_color;
void main() {
    vec2 uv = v_texcoord;
    // Select left or right half of side-by-side stereo frame
    uv.x = uv.x * 0.5 + float(u_eye) * 0.5;
    // Flip Y (SurfaceTexture provides inverted Y)
    uv.y = 1.0 - uv.y;
    frag_color = texture(u_texture, uv);
}
)";

static GLuint compile_shader(GLenum type, const char* source) {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, nullptr);
    glCompileShader(shader);

    GLint compiled = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (!compiled) {
        char log[512];
        glGetShaderInfoLog(shader, sizeof(log), nullptr, log);
        LOGE("Shader compile error: %s", log);
        glDeleteShader(shader);
        return 0;
    }
    return shader;
}

VideoRenderer::VideoRenderer() {}

VideoRenderer::~VideoRenderer() {
    destroy();
}

bool VideoRenderer::init() {
    GLuint vs = compile_shader(GL_VERTEX_SHADER, kVertexShader);
    GLuint fs = compile_shader(GL_FRAGMENT_SHADER, kFragmentShader);
    if (!vs || !fs) return false;

    program_ = glCreateProgram();
    glAttachShader(program_, vs);
    glAttachShader(program_, fs);
    glLinkProgram(program_);

    glDeleteShader(vs);
    glDeleteShader(fs);

    GLint linked = 0;
    glGetProgramiv(program_, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log[512];
        glGetProgramInfoLog(program_, sizeof(log), nullptr, log);
        LOGE("Program link error: %s", log);
        glDeleteProgram(program_);
        program_ = 0;
        return false;
    }

    u_eye_ = glGetUniformLocation(program_, "u_eye");
    u_texture_ = glGetUniformLocation(program_, "u_texture");

    // Create a VAO for the fullscreen triangle (no vertex data needed)
    glGenVertexArrays(1, &vao_);

    LOGI("VideoRenderer: initialized");
    return true;
}

void VideoRenderer::destroy() {
    if (vao_) { glDeleteVertexArrays(1, &vao_); vao_ = 0; }
    if (program_) { glDeleteProgram(program_); program_ = 0; }
}

void VideoRenderer::render_eye(int eye, GLuint video_texture, GLuint framebuffer,
                                int viewport_w, int viewport_h) {
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glViewport(0, 0, viewport_w, viewport_h);

    glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);

    glUseProgram(program_);

    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, video_texture);
    glUniform1i(u_texture_, 0);
    glUniform1i(u_eye_, eye);

    glBindVertexArray(vao_);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glBindVertexArray(0);

    glUseProgram(0);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, 0);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
}

void VideoRenderer::render_solid(float r, float g, float b, GLuint framebuffer,
                                  int viewport_w, int viewport_h) {
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glViewport(0, 0, viewport_w, viewport_h);
    glClearColor(r, g, b, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
}
