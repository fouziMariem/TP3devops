// Version courte pour la demo de saturation : 10 -> 150 RPS en 80 s.
// Meme principe que k6/ramp-150rps.js (duree reduite).
import http from 'k6/http';
import { check } from 'k6';

export const options = {
  scenarios: {
    demo_ramp: {
      executor: 'ramping-arrival-rate',
      startRate: 10,
      timeUnit: '1s',
      preAllocatedVUs: 50,
      maxVUs: 400,
      gracefulStop: '10s',
      tags: { scenario: 'demo-saturation' },
      stages: [
        { target: 50, duration: '15s' },
        { target: 50, duration: '15s' },
        { target: 150, duration: '30s' },
        { target: 150, duration: '20s' },
      ],
    },
  },
  discardResponseBodies: true,
  summaryTrendStats: ['avg', 'min', 'med', 'p(50)', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

const BASE_URL = __ENV.BASE_URL || 'http://localhost:8080';

export default function () {
  const payload = JSON.stringify({
    sku: `SKU-${(__VU % 10) + 1}`,
    quantity: (__ITER % 5) + 1,
    customer_id: `demo-${__VU}`,
  });
  const res = http.post(`${BASE_URL}/order`, payload, {
    headers: { 'Content-Type': 'application/json' },
    tags: { endpoint: 'POST /order' },
  });
  check(res, { 'HTTP 2xx': (r) => r.status >= 200 && r.status < 300 });
}
