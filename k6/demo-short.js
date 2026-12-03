// Version courte pour la demo : 50 RPS pendant 40 s au lieu de 3 min.
// Meme charge et meme endpoint que k6/steady-50rps.js.
import http from 'k6/http';
import { check } from 'k6';

export const options = {
  scenarios: {
    demo_steady: {
      executor: 'constant-arrival-rate',
      rate: 50,
      timeUnit: '1s',
      duration: '40s',
      preAllocatedVUs: 50,
      maxVUs: 200,
      gracefulStop: '10s',
      tags: { scenario: 'demo' },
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
