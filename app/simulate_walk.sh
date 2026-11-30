#!/bin/zsh
# 只在 iOS 模拟器里用：模拟器没有真的 GPS，这个脚本让"iPhone 的位置"
# 沿着 Google 给的真实步行路线移动：116th St & Broadway → 左转下台阶 → W 114th St（Butler Library）。
# 真 iPhone 不需要它，直接拿着手机走就行。
#
# 用法：  ./app/simulate_walk.sh          正常步行速度（1.4 米/秒，约 3 分钟走完）
#        ./app/simulate_walk.sh 4        快一点（4 米/秒）
#        ./app/simulate_walk.sh stop     停止，回到不动的位置

if [[ "$1" == "stop" ]]; then
  xcrun simctl location booted clear
  echo "已停止模拟位置"
  exit 0
fi

SPEED=${1:-1.4}
# Google 返回的路线形状（polyline）上的点
xcrun simctl location booted start --speed="$SPEED" --interval=1 \
  40.807480,-73.962610 \
  40.807610,-73.962920 \
  40.807330,-73.963130 \
  40.807330,-73.963150 \
  40.806370,-73.963830 \
  40.806160,-73.963340
echo "模拟器的位置开始沿路线移动（${SPEED} 米/秒）"
