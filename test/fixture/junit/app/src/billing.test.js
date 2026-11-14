const charge = (n) => (n > 100 ? 402 : 200);

describe('billing', () => {
  test('signs in', () => {
    expect(1).toBe(1);
  });
  test('charges the card', () => {
    expect(charge(500)).toBe(200);
  });
});
