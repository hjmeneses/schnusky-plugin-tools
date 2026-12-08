/*
 * obs-shadercheck: compiles an obs-shaderfilter .shader file the way OBS does,
 * for Direct3D 11 (Windows) and OpenGL (macOS/Linux), without opening OBS.
 *
 *   1. Wraps the file in obs-shaderfilter's effect template (filter or transition).
 *   2. Runs libobs' own effect parser (effect-parser.c), which splits the
 *      effect into vertex and pixel shaders.
 *   3. D3D: libobs-d3d11's token conversion + D3DCompile (vs_4_0 / ps_4_0),
 *      the same compiler and flags OBS uses.
 *      GL: libobs-opengl's HLSL->GLSL converter (gl-shaderparser.c) + glslang.
 *
 * Usage: obs-shadercheck [--d3d] [--gl] [--dump DIR] file.shader...
 * Exit code: 0 if every file compiles for every API checked, 1 otherwise.
 */

#include <windows.h>
#include <d3dcompiler.h>
#include <ctype.h>
#include <stdio.h>
#include <string.h>

#include <util/bmem.h>
#include <util/dstr.h>
#include <util/platform.h>
#include <util/base.h>
#include <graphics/graphics.h>
#include <graphics/effect.h>
#include <graphics/effect-parser.h>
#include <graphics/shader-parser.h>

#include "gl-shaderparser.h"
#include "template.h"

enum api { API_D3D, API_GL };

static enum api cur_api;
static const char *cur_file;
static const char *dump_dir;
static char glslang_path[MAX_PATH];
static int shader_failures;
static int dump_counter;
static bool verbose;
static bool raw_effect; /* --raw: whole effect file ("Override entire effect") */
static const char *cur_source; /* the .shader file as written */
static struct dstr generated;   /* code given to the last compiler run */

/* ---------------------------------------------------------------- logging */

/* Copies line `n` (1-based) of `text`, trimmed, into `out`. */
static bool get_line(const char *text, int n, char *out, size_t size)
{
	const char *p = text;
	for (int i = 1; i < n && p; i++) {
		p = strchr(p, '\n');
		if (p)
			p++;
	}
	if (!p || !*p)
		return false;
	while (*p == ' ' || *p == '\t')
		p++;
	size_t len = strcspn(p, "\r\n");
	while (len && (p[len - 1] == ' ' || p[len - 1] == '\t'))
		len--;
	if (len >= size)
		len = size - 1;
	memcpy(out, p, len);
	out[len] = 0;
	return true;
}

/* Undoes the GL converter's type renames, so GLSL lines can be found in the
 * HLSL-style file */
static void gl_to_hlsl(const char *in, char *out, size_t size)
{
	static const char *pairs[][2] = {{"vec2", "float2"}, {"vec3", "float3"}, {"vec4", "float4"},
					 {"ivec2", "int2"},  {"ivec3", "int3"},   {"ivec4", "int4"},
					 {"mat3", "float3x3"}, {"mat4", "float4x4"}};
	struct dstr s = {0};
	dstr_copy(&s, in);
	for (size_t i = 0; i < sizeof(pairs) / sizeof(pairs[0]); i++) {
		/* whole words only: "vec2" but not "ivec2" */
		struct dstr r = {0};
		const char *p = s.array;
		size_t wl = strlen(pairs[i][0]);
		while (p && *p) {
			const char *hit = strstr(p, pairs[i][0]);
			if (!hit) {
				dstr_cat(&r, p);
				break;
			}
			bool start = hit == s.array || !(isalnum((unsigned char)hit[-1]) || hit[-1] == '_');
			bool end = !(isalnum((unsigned char)hit[wl]) || hit[wl] == '_');
			dstr_ncat(&r, p, hit - p);
			dstr_cat(&r, start && end ? pairs[i][1] : pairs[i][0]);
			p = hit + wl;
		}
		dstr_move(&s, &r);
	}
	snprintf(out, size, "%s", s.array ? s.array : "");
	dstr_free(&s);
}

/* Line of the original file that has exactly this code, or 0 */
static int find_source_line(const char *code)
{
	if (!cur_source || strlen(code) < 4)
		return 0;
	char hlsl[1024];
	gl_to_hlsl(code, hlsl, sizeof(hlsl));
	char buf[1024];
	for (int n = 1; get_line(cur_source, n, buf, sizeof(buf)); n++) {
		if (strcmp(buf, code) == 0 || strcmp(buf, hlsl) == 0)
			return n;
	}
	return 0;
}

/* Prints compiler messages pointing at the user's file: the compilers see the
 * code libobs generated, so each message's line is looked up in the file. */
static void report(const char *msg, const char *generated)
{
	const char *p = msg;
	char prev[2048] = "";
	while (p && *p) {
		size_t len = strcspn(p, "\r\n");
		char line[2048];
		if (len >= sizeof(line))
			len = sizeof(line) - 1;
		memcpy(line, p, len);
		line[len] = 0;
		p += len;
		while (*p == '\r' || *p == '\n')
			p++;

		if (!*line || strstr(line, "compilation errors.") || strstr(line, "No code generated") ||
		    strstr(line, "compilation terminated"))
			continue;
		/* fxc repeats a warning once per unrolled loop iteration */
		if (strcmp(line, prev) == 0)
			continue;
		snprintf(prev, sizeof(prev), "%s", line);

		int gen_line = 0;
		const char *text = line;
		const char *paren = strstr(line, ")(");
		if (paren) { /* D3D: "file (Pixel shader, ...)(L,C-C): error X...: text" */
			gen_line = atoi(paren + 2);
			const char *colon = strstr(paren, "): ");
			if (colon)
				text = colon + 3;
		} else if (strncmp(line, "ERROR: 0:", 9) == 0 || strncmp(line, "WARNING: 0:", 11) == 0) {
			const char *num = strstr(line, "0:") + 2; /* GL: "ERROR: 0:L: 'x' : text" */
			gen_line = atoi(num);
			const char *colon = strchr(num, ':');
			text = colon ? colon + 1 : line;
			while (*text == ' ')
				text++;
		}

		printf("      %s\n", text);
		char code[1024];
		if (gen_line && generated && get_line(generated, gen_line, code, sizeof(code))) {
			int src = find_source_line(code);
			if (src)
				printf("        linea %d: %s\n", src, code);
			else if (strlen(code) >= 4 && strstr(effect_template_begin, code))
				printf("        (plantilla de obs-shaderfilter): %s\n", code);
			else
				printf("        (codigo generado, linea %d): %s\n", gen_line, code);
		}
	}
}

static void log_handler(int lvl, const char *msg, va_list args, void *p)
{
	(void)p;
	if (lvl > LOG_WARNING && !verbose)
		return;
	char buf[8192];
	vsnprintf(buf, sizeof(buf), msg, args);
	/* Consequences of a failed shader, already reported */
	if (!verbose && (strncmp(buf, "Pass (", 6) == 0 || strstr(buf, "Effect shader parameter not found")))
		return;
	/* The parsers report through blog: show it as part of the result */
	fprintf(stdout, "    %s\n", buf);
}

/* ----------------------------------------------------------- dump / exec */

static void dump_text(const char *suffix, const char *text)
{
	if (!dump_dir)
		return;
	char path[MAX_PATH];
	const char *base = strrchr(cur_file, '\\');
	const char *base2 = strrchr(cur_file, '/');
	if (base2 > base)
		base = base2;
	base = base ? base + 1 : cur_file;
	snprintf(path, sizeof(path), "%s\\%s.%d.%s", dump_dir, base, ++dump_counter, suffix);
	FILE *f = fopen(path, "wb");
	if (f) {
		fwrite(text, 1, strlen(text), f);
		fclose(f);
	}
}

/* Runs a command line and returns its exit code; output goes to `out`. */
static int run_capture(char *cmdline, struct dstr *out)
{
	SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
	HANDLE rd, wr;
	if (!CreatePipe(&rd, &wr, &sa, 0))
		return -1;
	SetHandleInformation(rd, HANDLE_FLAG_INHERIT, 0);

	STARTUPINFOA si = {sizeof(si)};
	si.dwFlags = STARTF_USESTDHANDLES;
	si.hStdOutput = wr;
	si.hStdError = wr;
	si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
	PROCESS_INFORMATION pi;
	if (!CreateProcessA(NULL, cmdline, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) {
		CloseHandle(rd);
		CloseHandle(wr);
		return -1;
	}
	CloseHandle(wr);

	char buf[4096];
	DWORD n;
	while (ReadFile(rd, buf, sizeof(buf), &n, NULL) && n)
		dstr_ncat(out, buf, n);
	CloseHandle(rd);

	WaitForSingleObject(pi.hProcess, INFINITE);
	DWORD code = 1;
	GetExitCodeProcess(pi.hProcess, &code);
	CloseHandle(pi.hProcess);
	CloseHandle(pi.hThread);
	return (int)code;
}

/* --------------------------------------------------------------- Direct3D */

static bool compile_d3d(const char *shader_str, const char *file, enum gs_shader_type type, char **errors)
{
	struct shader_parser parser;
	shader_parser_init(&parser);
	bool ok = shader_parse(&parser, shader_str, file);
	char *perr = shader_parser_geterrors(&parser);
	if (perr) {
		printf("    shader parser:\n%s\n", perr);
		bfree(perr);
	}
	if (!ok) {
		shader_parser_free(&parser);
		*errors = bstrdup("libobs shader parser failed");
		return false;
	}

	/* Same token replacements as ShaderProcessor::BuildString (libobs-d3d11) */
	struct dstr out = {0};
	dstr_copy(&out, "static const bool obs_glsl_compile = false;\n\n");
	struct cf_token *token = cf_preprocessor_get_tokens(&parser.cfp.pp);
	while (token->type != CFTOKEN_NONE) {
		if (strref_cmp(&token->str, "POSITION") == 0)
			dstr_cat(&out, "SV_Position");
		else if (strref_cmp(&token->str, "TARGET") == 0)
			dstr_cat(&out, "SV_Target");
		else if (strref_cmp(&token->str, "texture2d") == 0)
			dstr_cat(&out, "Texture2D");
		else if (strref_cmp(&token->str, "texture3d") == 0)
			dstr_cat(&out, "Texture3D");
		else if (strref_cmp(&token->str, "texture_cube") == 0)
			dstr_cat(&out, "TextureCube");
		else if (strref_cmp(&token->str, "sampler_state") == 0)
			dstr_cat(&out, "SamplerState");
		else if (strref_cmp(&token->str, "VERTEXID") == 0)
			dstr_cat(&out, "SV_VertexID");
		else
			dstr_ncat(&out, token->str.array, token->str.len);
		token++;
	}
	shader_parser_free(&parser);

	dump_text(type == GS_SHADER_VERTEX ? "d3d.vs.hlsl" : "d3d.ps.hlsl", out.array);
	dstr_copy(&generated, out.array);

	ID3DBlob *blob = NULL, *err = NULL;
	HRESULT hr = D3DCompile(out.array, out.len, file, NULL, NULL, "main",
				type == GS_SHADER_VERTEX ? "vs_4_0" : "ps_4_0", D3DCOMPILE_OPTIMIZATION_LEVEL3 /* = D3D10_SHADER_OPTIMIZATION_LEVEL3 */, 0, &blob,
				&err);
	dstr_free(&out);

	if (err && err->lpVtbl->GetBufferSize(err)) {
		const char *msg = (const char *)err->lpVtbl->GetBufferPointer(err);
		if (FAILED(hr))
			*errors = bstrdup(msg);
		else
		{
			printf("    D3D avisos (%s):\n", type == GS_SHADER_VERTEX ? "vertex" : "pixel");
			report(msg, generated.array);
		}
	}
	if (err)
		err->lpVtbl->Release(err);
	if (blob)
		blob->lpVtbl->Release(blob);
	if (FAILED(hr) && !*errors)
		*errors = bstrdup("D3DCompile failed");
	return SUCCEEDED(hr);
}

/* ----------------------------------------------------------------- OpenGL */

static bool compile_gl(const char *shader_str, const char *file, enum gs_shader_type type, char **errors)
{
	struct gl_shader_parser glsp;
	gl_shader_parser_init(&glsp, type);
	bool ok = gl_shader_parse(&glsp, shader_str, file);
	if (!ok) {
		gl_shader_parser_free(&glsp);
		*errors = bstrdup("libobs GL shader conversion failed");
		return false;
	}

	const char *stage = type == GS_SHADER_VERTEX ? "vert" : "frag";
	char tmp_dir[MAX_PATH], tmp_path[MAX_PATH];
	GetTempPathA(MAX_PATH, tmp_dir);
	snprintf(tmp_path, sizeof(tmp_path), "%sobs-shadercheck-%lu.%s", tmp_dir, GetCurrentProcessId(), stage);
	FILE *f = fopen(tmp_path, "wb");
	if (!f) {
		gl_shader_parser_free(&glsp);
		*errors = bstrdup("can't write the temporary GLSL file");
		return false;
	}
	/* OBS links vertex and pixel shaders as separate programs, so its
	 * gl_PerVertex redeclaration is valid there; glslang needs the extension
	 * spelled out (same line count: it replaces the blank line after #version) */
	dstr_replace(&glsp.gl_string, "#version 330\n\n",
		     "#version 330\n#extension GL_ARB_separate_shader_objects : enable\n");
	fwrite(glsp.gl_string.array, 1, glsp.gl_string.len, f);
	fclose(f);
	dump_text(type == GS_SHADER_VERTEX ? "gl.vert" : "gl.frag", glsp.gl_string.array);
	dstr_copy(&generated, glsp.gl_string.array);
	gl_shader_parser_free(&glsp);

	char cmd[MAX_PATH * 3];
	snprintf(cmd, sizeof(cmd), "\"%s\" \"%s\"", glslang_path, tmp_path);
	struct dstr out = {0};
	int code = run_capture(cmd, &out);
	DeleteFileA(tmp_path);

	/* glslang prints the file name first; keep only the messages */
	if (out.len) {
		dstr_replace(&out, tmp_path, stage);
		const char *p = out.array;
		if (strncmp(p, stage, strlen(stage)) == 0 && strchr(p, '\n'))
			p = strchr(p, '\n') + 1;
		if (*p && code == 0)
		{
			printf("    GL avisos (%s):\n", stage);
			report(p, generated.array);
		}
		else if (*p)
			*errors = bstrdup(p);
	}
	dstr_free(&out);

	if (code < 0 && !*errors)
		*errors = bstrdup("can't run glslang");
	else if (code != 0 && !*errors)
		*errors = bstrdup("glslang failed");
	return code == 0;
}

/* ------------------------------------------- graphics stubs for effect-parser */

static gs_shader_t *fake_shader(const char *shader, const char *file, char **error_string, enum gs_shader_type type)
{
	char *errors = NULL;
	dstr_free(&generated);
	bool ok = cur_api == API_D3D ? compile_d3d(shader, file, type, &errors) : compile_gl(shader, file, type, &errors);
	if (!ok) {
		shader_failures++;
		printf("    %s, shader de %s:\n", cur_api == API_D3D ? "D3D" : "GL",
		       type == GS_SHADER_VERTEX ? "vertices" : "pixeles");
		report(errors ? errors : "", generated.array);
		if (error_string)
			*error_string = errors;
		else
			bfree(errors);
		return NULL;
	}
	bfree(errors);
	return (gs_shader_t *)(uintptr_t)1;
}

gs_shader_t *gs_vertexshader_create(const char *shader, const char *file, char **error_string)
{
	return fake_shader(shader, file, error_string, GS_SHADER_VERTEX);
}

gs_shader_t *gs_pixelshader_create(const char *shader, const char *file, char **error_string)
{
	return fake_shader(shader, file, error_string, GS_SHADER_PIXEL);
}

gs_sparam_t *gs_shader_get_param_by_name(gs_shader_t *shader, const char *name)
{
	/* The effect parser only checks that the parameter exists in the shader */
	(void)name;
	return shader ? (gs_sparam_t *)(uintptr_t)1 : NULL;
}

const char *gs_preprocessor_name(void)
{
	return cur_api == API_D3D ? "_D3D11" : "_OPENGL";
}

/* ------------------------------------------------------------------- main */

static char *read_file(const char *path)
{
	FILE *f = fopen(path, "rb");
	if (!f)
		return NULL;
	fseek(f, 0, SEEK_END);
	long n = ftell(f);
	fseek(f, 0, SEEK_SET);
	char *buf = bmalloc((size_t)n + 1);
	fread(buf, 1, (size_t)n, f);
	buf[n] = 0;
	fclose(f);
	/* obs-shaderfilter loads the text with os_quick_read_utf8_file, which skips a BOM */
	if ((unsigned char)buf[0] == 0xEF && (unsigned char)buf[1] == 0xBB && (unsigned char)buf[2] == 0xBF)
		memmove(buf, buf + 3, (size_t)n - 2);
	return buf;
}

static int count_lines(const char *s)
{
	int n = 0;
	for (; *s; s++)
		n += *s == '\n';
	return n;
}

static bool check(const char *path, enum api api)
{
	char *text = read_file(path);
	if (!text) {
		printf("  can't read %s\n", path);
		return false;
	}

	/* Same assembly as obs-shaderfilter's shader_filter_reload_effect */
	struct dstr effect_text = {0};
	if (!raw_effect) {
		dstr_cat(&effect_text, effect_template_begin);
		dstr_cat(&effect_text, text);
		dstr_cat(&effect_text, effect_template_end);
	} else {
		dstr_cat(&effect_text, text);
	}
	char *source = text;

	if (api == API_GL) {
		dstr_replace(&effect_text, "[loop]", "");
		dstr_insert(&effect_text, 0, "#define OPENGL 1\n");
	}

	cur_api = api;
	cur_file = path;
	cur_source = source;
	shader_failures = 0;
	dump_text(api == API_D3D ? "d3d.effect" : "gl.effect", effect_text.array);

	gs_effect_t *effect = bzalloc(sizeof(gs_effect_t));
	effect->effect_path = bstrdup(path);
	struct effect_parser parser;
	ep_init(&parser);
	bool ok = ep_parse(&parser, effect, effect_text.array, path);
	/* Errors in the effect itself (a shader that failed to compile was
	 * already reported). Their lines count the template: map them back. */
	char *errs = shader_failures ? NULL : error_data_buildstring(&parser.cfp.error_list);
	if (errs && *errs) {
		int offset = raw_effect ? 0 : count_lines(effect_template_begin);
		if (api == API_GL)
			offset++;
		printf("    efecto:\n");
		for (char *line = strtok(errs, "\r\n"); line; line = strtok(NULL, "\r\n")) {
			char *pos = strstr(line, " (");
			int l = 0, c = 0;
			if (pos && sscanf(pos, " (%d, %d)", &l, &c) == 2) {
				char *msg = strstr(pos, "): ");
				printf("      linea %d: %s\n", l - offset, msg ? msg + 3 : line);
			} else {
				printf("      %s\n", line);
			}
		}
	}
	bfree(errs);
	ep_free(&parser);
	dstr_free(&effect_text);
	cur_source = NULL;
	bfree(source);
	/* the effect leaks on purpose: freeing it needs a graphics device */

	ok = ok && shader_failures == 0;
	printf("  %-4s %s\n", api == API_D3D ? "D3D" : "GL", ok ? "OK" : "ERROR");
	return ok;
}

int main(int argc, char **argv)
{
	bool want_d3d = false, want_gl = false;
	int first = 1;
	for (; first < argc && argv[first][0] == '-'; first++) {
		if (strcmp(argv[first], "--d3d") == 0)
			want_d3d = true;
		else if (strcmp(argv[first], "--gl") == 0)
			want_gl = true;
		else if (strcmp(argv[first], "--verbose") == 0)
			verbose = true;
		else if (strcmp(argv[first], "--raw") == 0)
			raw_effect = true;
		else if (strcmp(argv[first], "--dump") == 0 && first + 1 < argc)
			dump_dir = argv[++first];
		else {
			fprintf(stderr, "unknown option %s\n", argv[first]);
			return 2;
		}
	}
	if (first >= argc) {
		fprintf(stderr, "usage: obs-shadercheck [--d3d] [--gl] [--dump DIR] [--verbose] file.shader...\n");
		return 2;
	}
	if (!want_d3d && !want_gl)
		want_d3d = want_gl = true;

	/* glslang next to the exe, or in ..\glslang\bin */
	char exe_dir[MAX_PATH];
	GetModuleFileNameA(NULL, exe_dir, MAX_PATH);
	*strrchr(exe_dir, '\\') = 0;
	snprintf(glslang_path, sizeof(glslang_path), "%s\\glslang.exe", exe_dir);
	if (GetFileAttributesA(glslang_path) == INVALID_FILE_ATTRIBUTES)
		snprintf(glslang_path, sizeof(glslang_path), "%s\\..\\glslang\\bin\\glslang.exe", exe_dir);
	if (want_gl && GetFileAttributesA(glslang_path) == INVALID_FILE_ATTRIBUTES) {
		fprintf(stderr, "glslang.exe not found (%s)\n", glslang_path);
		return 2;
	}

	base_set_log_handler(log_handler, NULL);

	bool all_ok = true;
	for (int i = first; i < argc; i++) {
		printf("%s\n", argv[i]);
		if (want_d3d)
			all_ok &= check(argv[i], API_D3D);
		if (want_gl)
			all_ok &= check(argv[i], API_GL);
	}
	return all_ok ? 0 : 1;
}
