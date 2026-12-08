/*
 * dummyobs: compila shaders y efectos con libobs de verdad, sin la interfaz de OBS.
 *
 * Arranca libobs con el módulo gráfico real (libobs-opengl o libobs-d3d11), así que cada
 * shader lo compila el driver de la tarjeta de video, igual que dentro de OBS.
 *
 *   .shader  se crea un filtro de obs-shaderfilter (el plugin real) con el archivo; el
 *            plugin arma el efecto con su plantilla y deja el error en "last_error"
 *   .effect  gs_effect_create_from_file, como hacen los plugins nativos
 *
 * Uso: dummyobs [-gl | -d3d] [-v] [-sf <obs-shaderfilter.dll|.so> <su carpeta data>] <obs-dir> archivo...
 *   <obs-dir>  OBS instalado: en Windows su carpeta (C:/Program Files/obs-studio), en Linux su
 *              prefijo (/usr/local o /usr). De ahí salen los datos de libobs y obs-shaderfilter.
 *   -sf        obs-shaderfilter en otra ruta (por ejemplo instalado como plugin de usuario)
 * Código de salida: número de archivos que no compilaron.
 */

#include <obs.h>
#include <util/base.h>
#include <util/dstr.h>
#include <util/platform.h>
#include <util/threading.h>

#ifndef _WIN32
#include <obs-nix-platform.h>
#include <X11/Xlib.h>
#endif

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static bool verbose = false;
static struct dstr captured = {0}; // advertencias y errores desde el último archivo

static void log_handler(int level, const char *fmt, va_list args, void *param)
{
	(void)param;
	char buf[8192];
	vsnprintf(buf, sizeof(buf), fmt, args);
	if (verbose)
		fprintf(stderr, "  [log] %s\n", buf);
	if (level <= LOG_WARNING) {
		dstr_cat(&captured, buf);
		dstr_cat(&captured, "\n");
	}
}

static bool ends_with(const char *s, const char *suffix)
{
	size_t a = strlen(s), b = strlen(suffix);
	return a >= b && astrcmpi(s + a - b, suffix) == 0;
}

static void print_errors(const char *errors)
{
	if (!errors || !*errors)
		return;
	char *copy = bstrdup(errors);
	for (char *line = strtok(copy, "\n"); line; line = strtok(NULL, "\n"))
		if (*line)
			printf("      %s\n", line);
	bfree(copy);
}

static os_event_t *updated;
static volatile long ticks;

static void on_tick(void *param, float seconds)
{
	(void)param;
	(void)seconds;
	os_atomic_inc_long(&ticks);
}

static void on_update(void *param, calldata_t *cd)
{
	(void)param;
	(void)cd;
	os_event_signal(updated);
}

static bool check_shader(const char *path)
{
	// Sin el módulo, OBS igual crea una fuente "faltante": hay que comprobar que el tipo exista
	if (!obs_source_get_display_name("shader_filter")) {
		printf("      obs-shaderfilter no está cargado\n");
		return false;
	}
	obs_data_t *settings = obs_data_create();
	obs_data_set_bool(settings, "from_file", true);
	obs_data_set_string(settings, "shader_file_name", path);
	obs_source_t *filter = obs_source_create_private("shader_filter", "dummyobs", settings);
	obs_data_release(settings);
	if (!filter) {
		printf("      no se pudo crear el filtro\n");
		return false;
	}

	// libobs deja pendiente el update de los filtros con video hasta el siguiente tick del hilo de
	// video, y ahí es donde obs-shaderfilter compila el efecto. Se espera la señal "update" del
	// filtro; si pasan dos ticks sin ella, el update ocurrió antes de conectarse a la señal.
	os_event_reset(updated);
	signal_handler_t *sh = obs_source_get_signal_handler(filter);
	signal_handler_connect(sh, "update", on_update, NULL);
	long t0 = os_atomic_load_long(&ticks);
	bool done = false;
	for (int i = 0; i < 60 && !done; i++) {
		if (os_event_timedwait(updated, 50) == 0 || os_atomic_load_long(&ticks) - t0 >= 2)
			done = true;
	}
	signal_handler_disconnect(sh, "update", on_update, NULL);
	if (!done) {
		printf("      el hilo de video no avanzó en 3 s\n");
		obs_source_release(filter);
		return false;
	}

	obs_data_t *s = obs_source_get_settings(filter);
	const char *err = obs_data_get_string(s, "last_error");
	bool ok = !err || !*err;
	if (!ok)
		print_errors(err);
	obs_data_release(s);
	obs_source_release(filter);
	return ok;
}

static bool check_effect(const char *path)
{
	char *errors = NULL;
	obs_enter_graphics();
	gs_effect_t *effect = gs_effect_create_from_file(path, &errors);
	if (effect)
		gs_effect_destroy(effect);
	obs_leave_graphics();
	if (!effect)
		print_errors(errors && *errors ? errors : captured.array);
	bfree(errors);
	return effect != NULL;
}

int main(int argc, char **argv)
{
	const char *module_name = "libobs-opengl";
	const char *sf_bin = NULL, *sf_data = NULL;
	int first = 1;
	for (; first < argc && argv[first][0] == '-'; first++) {
		if (strcmp(argv[first], "-sf") == 0 && first + 2 < argc) {
			sf_bin = argv[++first];
			sf_data = argv[++first];
			continue;
		}
		if (strcmp(argv[first], "-gl") == 0)
			module_name = "libobs-opengl";
		else if (strcmp(argv[first], "-d3d") == 0)
			module_name = "libobs-d3d11";
		else if (strcmp(argv[first], "-v") == 0)
			verbose = true;
	}
	if (argc - first < 2) {
		fprintf(stderr, "uso: dummyobs [-gl | -d3d] [-v] [-sf <bin> <data>] <obs-dir> archivo...\n");
		return 255;
	}
	const char *obs_dir = argv[first++];
	struct dstr gfx = {0};
#ifdef _WIN32
	// Ruta completa: libobs no busca el módulo gráfico en PATH
	dstr_printf(&gfx, "%s/bin/64bit/%s", obs_dir, module_name);
#else
	dstr_copy(&gfx, module_name); // dlopen lo encuentra en las rutas del sistema
#endif
	const char *module = gfx.array;

	base_set_log_handler(log_handler, NULL);
	os_event_init(&updated, OS_EVENT_TYPE_MANUAL);
#ifndef _WIN32
	// libobs-opengl en Linux necesita una pantalla (en WSL la da WSLg)
	Display *display = XOpenDisplay(NULL);
	if (!display) {
		fprintf(stderr, "no hay pantalla X11 (DISPLAY)\n");
		return 255;
	}
	obs_set_nix_platform(OBS_NIX_PLATFORM_X11_EGL);
	obs_set_nix_platform_display(display);
#endif
	if (!obs_startup("en-US", NULL, NULL)) {
		fprintf(stderr, "obs_startup falló\n");
		return 255;
	}

	struct dstr p = {0};
#ifdef _WIN32
	dstr_printf(&p, "%s/data/libobs/", obs_dir);
#else
	dstr_printf(&p, "%s/share/obs/libobs/", obs_dir);
#endif
	obs_add_data_path(p.array);

	struct obs_video_info ovi = {0};
	ovi.graphics_module = module;
	ovi.fps_num = 30;
	ovi.fps_den = 1;
	ovi.base_width = ovi.output_width = 640;
	ovi.base_height = ovi.output_height = 360;
	ovi.output_format = VIDEO_FORMAT_NV12;
	ovi.colorspace = VIDEO_CS_709;
	ovi.range = VIDEO_RANGE_PARTIAL;
	ovi.adapter = 0;
	ovi.gpu_conversion = true;
	ovi.scale_type = OBS_SCALE_BICUBIC;
	int rc = obs_reset_video(&ovi);
	if (rc != OBS_VIDEO_SUCCESS) {
		fprintf(stderr, "obs_reset_video con %s falló (%d)\n%s", module, rc,
			captured.array ? captured.array : "");
		obs_shutdown();
		return 255;
	}

	obs_add_tick_callback(on_tick, NULL);

	// El obs-shaderfilter instalado
	obs_module_t *mod = NULL;
	struct dstr bin = {0}, data = {0};
	if (sf_bin) {
		dstr_copy(&bin, sf_bin);
		dstr_copy(&data, sf_data);
	} else {
#ifdef _WIN32
		dstr_printf(&bin, "%s/obs-plugins/64bit/obs-shaderfilter.dll", obs_dir);
		dstr_printf(&data, "%s/data/obs-plugins/obs-shaderfilter/", obs_dir);
#else
		dstr_printf(&bin, "%s/lib/x86_64-linux-gnu/obs-plugins/obs-shaderfilter.so", obs_dir);
		dstr_printf(&data, "%s/share/obs/obs-plugins/obs-shaderfilter/", obs_dir);
#endif
	}
	bool have_filter = obs_open_module(&mod, bin.array, data.array) == MODULE_SUCCESS && obs_init_module(mod);
	if (!have_filter)
		fprintf(stderr, "aviso: no se pudo cargar obs-shaderfilter; los .shader fallarán\n");

	obs_enter_graphics();
	int device = gs_get_device_type();
	obs_leave_graphics();
	printf("OBS %s, %s\n", obs_get_version_string(), device == GS_DEVICE_OPENGL ? "OpenGL" : "Direct3D 11");

	int failed = 0;
	for (int i = first; i < argc; i++) {
		dstr_free(&captured);
		char *path = bstrdup(argv[i]);
		for (char *c = path; *c; c++)
			if (*c == '\\')
				*c = '/';
		bool ok;
		printf("%s\n", argv[i]);
		if (ends_with(path, ".effect"))
			ok = check_effect(path);
		else
			ok = check_shader(path);
		printf("  %s\n", ok ? "OK" : "ERROR");
		if (!ok)
			failed++;
		bfree(path);
	}

	dstr_free(&p);
	dstr_free(&bin);
	dstr_free(&data);
	dstr_free(&captured);
	obs_remove_tick_callback(on_tick, NULL);
	obs_shutdown();
	return failed;
}
