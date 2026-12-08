if [[ "$1" == "stop" ]]; then
  xcrun simctl location booted clear
  echo "已停止模拟位置"
  exit 0
fi

SPEED=${1:-1.4}
# Points on the route polyline returned by Google.
xcrun simctl location booted start --speed="$SPEED" --interval=1 \
  40.807480,-73.962610 \
  40.807610,-73.962920 \
  40.807330,-73.963130 \
  40.807330,-73.963150 \
  40.806370,-73.963830 \
  40.806160,-73.963340
echo "模拟器的位置开始沿路线移动（${SPEED} 米/秒）"
