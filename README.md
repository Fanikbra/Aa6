# AURA AA v4.6 для The Walking Dead 2 (Telltale engine, libGameEngine.so, ARMv7 + GLES2)

## Как это работает
Шейдеры игры лежат не в .so, а в архивах данных (FullScreenFXAA.fx -> GLSL). Поэтому патчить .so бессмысленно:
libAuraAA.so перехватывает GL-вызовы движка (патч GOT libGameEngine.so), на лету подменяет фрагментный шейдер
FXAA на aura_aa46_twd2.fsh, сама подаёт ему uniform'ы и читает конфиг из files/.

## Сборка

В репозитории настроен GitHub Actions: при push в `main` или вручную через **Actions → Build AURA AA (ARMv7) → Run workflow** собирается библиотека для `armeabi-v7a`.

Локальная сборка из корня репозитория (при установленном Android NDK):

```bash
ndk-build NDK_PROJECT_PATH=. APP_BUILD_SCRIPT=Android.mk NDK_APPLICATION_MK=Application.mk
```

Результат: `libs/armeabi-v7a/libAuraAA.so`. В GitHub Actions готовая библиотека прикладывается как artifact `AuraAA-armv7`.

## Подключение в APK (smali)
Сразу после строки, где грузится GameEngine:
    const-string v0, "GameEngine"
    invoke-static {v0}, Ljava/lang/System;->loadLibrary(Ljava/lang/String;)V
добавить
    const-string v0, "AuraAA"
    invoke-static {v0}, Ljava/lang/System;->loadLibrary(Ljava/lang/String;)V
(если GameEngine грузится через SDL/dlopen - просто добавь loadLibrary("AuraAA") в onCreate/static-блок: библиотека сама
ждёт появления libGameEngine.so до 60 с).

## Файлы в Android/data/<пакет>/files/
- AuraAA.ini
- aura_aa46_twd2.fsh
Лог: AuraAA.log (там видно: заменён ли шейдер, на каком уровне скомпилился, ошибки компиляции).

## Первый запуск / если не заработало
1. Посмотри AuraAA.log. Должно быть "FXAA fragment shader N replaced" и "program N linked with AURA AA".
2. Нет строки "replaced": поставь DumpShaders=1, запусти сцену, пришли файлы из files/AuraAADump/ (fs с FXAA) - подстрою Match/Sampler.
3. Картинка перевёрнута или сдвинута: FlipY=1. Сцена мылится: проверь RenderScale.
4. Debug=1 показывает маски краёв - быстро видно, что проход вообще работает.