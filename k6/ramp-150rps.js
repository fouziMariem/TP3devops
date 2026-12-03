// Scenario de saturation : montee progressive de 10 a 150 RPS.
// Le palier a 50 RPS permet de comparer avec le regime nominal, puis la
// montee vers 150 RPS fait apparaitre le point d'inflexion (Rate plafonne,
// Duration explose) lorsque pricing-engine est limite a 100m de CPU.
import http from 'k6/http';
import { check } from 'k6';

export const options = {
  scenarios: {
    ramp_to_150rps: {
      executor: 'ramping-arrival-rate',
      startRate: 10,
      timeUnit: '1s',
      preAllocatedVUs: 100,
      maxVUs: 600,
      gracefulStop: '20s',
      tags: { scenario: 'saturation' },
      stages: [
        { target: 50, duration: '60s' },  // montée initiale
        { target: 50, duration: '30s' },  // palier de référence
        { target: 150, duration: '60s' }, // montée vers la saturation
        { target: 150, duration: '60s' }, // maintien à 150 RPS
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
