#version 440
layout(location = 0) in vec2 qt_TexCoord0;
layout(location = 0) out vec4 fragColor;
layout(std140, binding = 0) uniform buf {
    mat4 qt_Matrix;
    float qt_Opacity;
    float sinRot;
    float cosRot;
    float topLight;
};
layout(binding = 1) uniform sampler2D maskSource;

void main() {
    vec2 p = qt_TexCoord0 - vec2(0.5);
    float yLocal = p.x * sinRot + p.y * cosRot;
    float t = yLocal / 1.5 + 0.5;
    float grad = (1.0 - clamp((t - 0.17) / 0.38, 0.0, 1.0)) * topLight;
    float a = grad * texture(maskSource, qt_TexCoord0).a * qt_Opacity;
    fragColor = vec4(a);
}
