#!/bin/bash
# Собирает build/Sound Mixer.app. Опции:
#   --install   скопировать в /Applications
#   --run       запустить после сборки
# Подпись: SIGN_IDENTITY=<имя или SHA-1 сертификата>. Без неё скрипт берёт первый
# сертификат «Apple Development», а если его нет — подписывает ad-hoc.
set -euo pipefail
cd "$(dirname "$0")/.."

INSTALL=0
RUN=0
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --run) RUN=1 ;;
        *) echo "Неизвестная опция: $arg" >&2; exit 1 ;;
    esac
done

swift build -c release
BIN_DIR=$(swift build -c release --show-bin-path)

APP="build/Sound Mixer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/SoundMixer" "$APP/Contents/MacOS/SoundMixer"
cp Resources/Info.plist "$APP/Contents/Info.plist"

IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | awk '/Apple Development/ { print $2; exit }')
fi
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="-"
    echo "Подписываю ad-hoc: после каждой пересборки macOS заново спросит разрешение на запись звука."
fi
codesign --force --sign "$IDENTITY" "$APP"

if [[ $INSTALL == 1 ]]; then
    pkill -x SoundMixer 2>/dev/null || true
    rm -rf "/Applications/Sound Mixer.app"
    cp -R "$APP" /Applications/
    APP="/Applications/Sound Mixer.app"
    echo "Установлено в $APP"
fi

if [[ $RUN == 1 ]]; then
    pkill -x SoundMixer 2>/dev/null || true
    open "$APP"
fi

echo "Готово: $APP"
