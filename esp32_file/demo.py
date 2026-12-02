import gc
import time
import json
from risk_model import RiskEngine

gc.collect()
print('Free memory before loading:', gc.mem_free())
engine = RiskEngine()
gc.collect()
print('Free memory after loading:', gc.mem_free())
data = {'target_count':2,'alarm':True,'targets':[
    {'distance_m':6,'angle_deg':-10,'speed_kmh':18,'approaching':True,'snr':85},
    {'distance_m':12,'angle_deg':35,'speed_kmh':7,'approaching':False,'snr':62}
]}
start = time.ticks_us()
result = engine.predict(data)
result['inference_ms'] = time.ticks_diff(time.ticks_us(),start)/1000
print(json.dumps(result))
