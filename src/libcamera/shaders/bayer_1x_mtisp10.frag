/* SPDX-License-Identifier: BSD-2-Clause */
/*
 * Based on bayer_1x_packed.frag (Morgan McGuire / Linaro Ltd).
 *
 * bayer_1x_mtisp10.frag - Fragment shader code for MediaTek MTISP 10-bit
 * packed raw Bayer formats (contiguous little-endian 40-bit stream of four
 * 10-bit samples per 5 bytes).
 */

#ifdef GL_ES
precision highp float;
#endif

varying vec2 textureOut;

/* the texture size in pixels */
uniform vec2 tex_size;
uniform vec2 tex_step;
uniform vec2 tex_bayer_first_red;

uniform sampler2D tex_y;
uniform vec3 awb;
uniform mat3 ccm;
uniform vec3 blacklevel;
uniform float gamma;
uniform float contrastExp;

#if defined(APPLY_LSC)
uniform sampler2D lsc_tex;
#endif

float apply_contrast(float value)
{
	/* Apply simple S-curve */
	if (value < 0.5)
		return 0.5 * pow(value / 0.5, contrastExp);
	else
		return 1.0 - 0.5 * pow((1.0 - value) / 0.5, contrastExp);
}

/*
 * Decode one 10-bit sample from the MTISP 40-bit little-endian bitstream:
 *   p0 =  b0       | ((b1 & 0x03) << 8)
 *   p1 = (b1 >> 2) | ((b2 & 0x0f) << 6)
 *   p2 = (b2 >> 4) | ((b3 & 0x3f) << 4)
 *   p3 = (b3 >> 6) | ( b4         << 2)
 */
float fetch_mtisp10(float px, float py)
{
	float x = clamp(px, 0.0, tex_size.x - 1.0);
	float y = clamp(py, 0.0, tex_size.y - 1.0) * tex_step.y;
	float group = floor(x / 4.0);
	float rem = x - group * 4.0;
	float base_x = group * 5.0;

	float b0 = floor(texture2D(tex_y, vec2((base_x + rem) * tex_step.x, y)).r * 255.0 + 0.5);
	float b1 = floor(texture2D(tex_y, vec2((base_x + rem + 1.0) * tex_step.x, y)).r * 255.0 + 0.5);

	float val;
	if (rem < 0.5)
		val = b0 + mod(b1, 4.0) * 256.0;
	else if (rem < 1.5)
		val = floor(b0 / 4.0) + mod(b1, 16.0) * 64.0;
	else if (rem < 2.5)
		val = floor(b0 / 16.0) + mod(b1, 64.0) * 16.0;
	else
		val = floor(b0 / 64.0) + b1 * 4.0;

	return val / 1023.0;
}

void main(void)
{
	vec3 rgb;
	vec2 center_pixel = floor(textureOut * tex_size);
	vec2 alternate = mod(center_pixel.xy + tex_bayer_first_red, 2.0);
	bool even_col = alternate.x < 1.0;
	bool even_row = alternate.y < 1.0;

	float C = fetch_mtisp10(center_pixel.x, center_pixel.y);
	vec4 patterns = vec4(
		fetch_mtisp10(center_pixel.x, center_pixel.y - 1.0),		/* A0: (0,-1) */
		fetch_mtisp10(center_pixel.x - 1.0, center_pixel.y),		/* B0: (-1,0) */
		fetch_mtisp10(center_pixel.x - 1.0, center_pixel.y - 1.0),	/* D0: (-1,-1) */
		fetch_mtisp10(center_pixel.x + 1.0, center_pixel.y - 1.0));	/* D1: (1,-1) */
	vec4 temp = vec4(
		fetch_mtisp10(center_pixel.x, center_pixel.y + 1.0),		/* A1: (0,1) */
		fetch_mtisp10(center_pixel.x + 1.0, center_pixel.y),		/* B1: (1,0) */
		fetch_mtisp10(center_pixel.x + 1.0, center_pixel.y + 1.0),	/* D3: (1,1) */
		fetch_mtisp10(center_pixel.x - 1.0, center_pixel.y + 1.0));	/* D2: (-1,1) */
	patterns = (patterns + temp) * 0.5;
	patterns.w = (patterns.z + patterns.w) * 0.5;
	patterns.z = (patterns.x + patterns.y) * 0.5;

	rgb = even_col ?
		(even_row ?
			vec3(C, patterns.zw) :
			vec3(patterns.x, C, patterns.y)) :
		(even_row ?
			vec3(patterns.y, C, patterns.x) :
			vec3(patterns.wz, C));

	rgb = (rgb - blacklevel) / (1.0 - blacklevel);

#if defined(APPLY_LSC)
	rgb = rgb * (texture2D(lsc_tex, textureOut).rgb * 4.0);
#endif

	rgb = clamp(rgb * awb, vec3(0.0), vec3(1.0));
	rgb = ccm * rgb;

	rgb = clamp(rgb, 0.0, 1.0);
	rgb.r = apply_contrast(rgb.r);
	rgb.g = apply_contrast(rgb.g);
	rgb.b = apply_contrast(rgb.b);

	rgb = pow(rgb, vec3(gamma));

#if defined(SWAP_BLUE)
	gl_FragColor = vec4(rgb.bgr, 1.0);
#else
	gl_FragColor = vec4(rgb, 1.0);
#endif
}
