// Scenario nominal : 50 requetes/seconde pendant 3 minutes sur POST /order.
// Executeur "constant-arrival-rate" : le debit est impose, independamment
// du temps de reponse (contrairement a un nombre fixe de VUs).
import http from 'k6/http';
import { check } from 'k6';

export const options = {
  scenarios: {
    steady_50rps: {
      executor: 'constant-arrival-rate',
      rate: 50,
      timeUnit: '1s',
      duration: '3m',
      preAllocatedVUs: 50,
      maxVUs: 200,
      gracefulStop: '20s',
      tags: { scenario: 'nominal' },
    },
  },
  discardResponseBodies: true,
  summaryTrendStats: ['avg', 'min', 'med', 'p(50)', 'p(90)', 'p(95)', 'p(99)', 'max'],
  thresholds: {
    // Seuils volontairement larges : les scenarios injectent des erreurs.
    http_req_duration: ['p(99)<5000'],
  },
};

const BASE_URL = __ENV.BASE_URL || 'http://localhost:8080';

export default function () {
  const payload = JSON.stringify({
    sku: `SKU-${(__VU % 10) + 1}`,
    quantity: (__ITER % 5) + 1,
    customer_id: `customer-${__VU}`,
  });

  const res = http.post(`${BASE_URL}/order`, payload, {
    headers: { 'Content-Type': 'application/json' },
    tags: { endpoint: 'POST /order' },
  });

  check(res, {
    'HTTP 2xx': (r) => r.status >= 200 && r.status < 300,
  });
}
