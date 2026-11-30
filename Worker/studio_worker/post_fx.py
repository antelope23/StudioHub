"""Optional effect models applied in signal order to the selected stem."""

VOCAL_POST_FX_PRESETS = {None, "fast-preview", "clean-acapella", "full-beat-6-stem", "pro-beat-drum-kit-10-stem"}
POST_FX_MODELS = {
    "dereverb": ("dereverb-anvuew", ("noreverb",)),
    # Gabox names the cleaned output Instrumental for both input types.
    "denoise": ("denoise-gabox", ("instrumental",)),
    "karaoke": ("karaoke-anvuew", ("vocals", "instrumental")),
}


def apply_post_fx(render, effects, stems, stem, span):
    original = stems[stem]
    source = original
    start, end = span
    width = (end - start) / len(effects)
    for index, effect in enumerate(effects):
        model, outputs = POST_FX_MODELS[effect]
        effect_span = (start + index * width, start + (index + 1) * width)
        tracks, = render.predict(stem, effect_span, source, ((model, outputs),), effect=effect)
        if effect == "karaoke":
            # The model predicts lead and the inference backend derives the backing residual.
            for native_stem, name in (("vocals", "vocals_lead"), ("instrumental", "vocals_backing")):
                stems[name] = tracks[native_stem].rename(original.with_name(f"{name}.wav"))
            original.unlink()
            del stems[stem]
            return
        source = tracks[outputs[0]]
    source.replace(original)
