/*
 * 64-bit pass-through shim for Yandex's audio_metrics ALSA pcm plugin
 * (Yandex Station 2 / yandexstation_2, sound card AMLAUGESOUND).
 *
 * Background
 * ----------
 * Station 2 asound.conf routes playback through:
 *   pcm.!default (asym) -> dmix_spk_plug (plug)
 *        -> playback_metrics_tap (type audio_metrics, slave.pcm "dmix_spk")
 *             -> dmix_spk (dmix, ipc_key 1024) -> hw:0,0
 * The stock audio_metrics module is 32-bit only (/usr/lib/alsa-lib/...): the
 * 64-bit daemon (bundled 64-bit libasound 1.2.14 in lib64/) searches for
 * modules via ALSA_PLUGIN_DIR (this package's lib64/alsa-lib) and has no
 * 64-bit copy of audio_metrics -> snd_pcm_open("plug:default") fails, the
 * kernel substream stays closed and no sound comes out of the speaker, while
 * the Spotify session reports "playing".
 *
 * audio_metrics is a quasar telemetry tap: audio-wise it is a pure
 * pass-through to its slave. This shim reproduces exactly that -- open the
 * slave named in the plugin's own asound.conf node ("slave.pcm") and return
 * the handle; the outer plug layers (and the rate_speexrate shim) do all
 * conversion.
 *
 * Loader contract (verified against alsa-lib 1.2.14 source)
 * ---------------------------------------------------------
 *  1. Entry signature -- src/pcm/pcm.c calls the plugin with 6 args:
 *         open_func(pcmp, name, pcm_root, pcm_conf, stream, mode)
 *     where pcm_conf is the plugin's own asound.conf node.
 *  2. Versioned symbol -- snd_dlsym_verify() (src/dlmisc.c) probes
 *         "_" + entry + "__STRING(SND_PCM_DLSYM_VERSION)"
 *       = "__snd_pcm_audio_metrics_open_dlsym_pcm_001"
 *       (SND_PCM_DLSYM_VERSION is defined in include/pcm.h). Stock plugins
 *        emit it via SND_DLSYM_BUILD_VERSION. Without it the load fails:
 *        "unable to verify version for symbol _snd_pcm_audio_metrics_open".
 *
 * Build: freestanding, no libc refs, no DT_NEEDED -- the same profile as
 * rate_samplerate.c (see the Makefile rule). The snd_* references resolve
 * against the caller's 64-bit libasound at dlopen (RTLD_NOW) time.
 */

#include <stddef.h>
#include <errno.h>

typedef struct _snd_config snd_config_t;
typedef struct _snd_pcm snd_pcm_t;

extern int snd_pcm_open(snd_pcm_t **handle, const char *name,
                        int stream, int mode);
extern int snd_config_search(snd_config_t *config, const char *pattern,
                             snd_config_t **result);
/* NOTE: snd_config_get_value is a header macro, NOT an exported symbol in
 * libasound -> "undefined symbol" at dlopen. Use the exported
 * snd_config_get_string (same as the stock plugins). */
extern int snd_config_get_string(snd_config_t *t, const char **str);

/* 6-arg entry point, exactly as called by alsa-lib (src/pcm/pcm.c).
 * `conf` is the plugin instance node from asound.conf:
 *   playback_metrics_tap { type audio_metrics; ... slave.pcm "dmix_spk"; } */
int _snd_pcm_audio_metrics_open(snd_pcm_t **pcmp, const char *name,
                                snd_config_t *root, snd_config_t *conf,
                                int stream, int mode)
{
    snd_config_t *slave = NULL;
    const char *slave_name = NULL;
    int rc;

    (void)name;
    (void)root;
    if (!pcmp)
        return -EINVAL;

    /* Search only the plugin's own node (not the whole asound.conf tree) so
     * we never pick another plugin's slave (e.g. pcm.soft_volume's). */
    if (conf && snd_config_search(conf, "slave.pcm", &slave) == 0 && slave) {
        const char *val = NULL;
        if (snd_config_get_string(slave, &val) == 0)
            slave_name = val;
    }

    if (!slave_name)
        return -ENXIO; /* no slave to pass through to */

    rc = snd_pcm_open(pcmp, slave_name, stream, mode);
    return rc;
}

/* Versioned-symbol stub probed by snd_dlsym_verify() (contract point 2).
 * Only its existence matters; the value is never read. */
char __snd_pcm_audio_metrics_open_dlsym_pcm_001;
