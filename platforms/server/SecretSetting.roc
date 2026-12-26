## The private startup-setting reference carried by a Secret.
SecretSetting :: { name : Str, text : Str }.{
    named : Str, Str -> SecretSetting
    named = |setting_name, text| { name: setting_name, text }

    unnamed : Str -> SecretSetting
    unnamed = |text| { name: "", text }

    name : SecretSetting -> Str
    name = |setting| setting.name

    value : SecretSetting -> Str
    value = |setting| setting.text

    to_inspect : SecretSetting -> Str
    to_inspect = |_| "<secret setting>"
}
