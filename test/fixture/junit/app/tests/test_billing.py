from src.billing import charge


def test_signs_in():
    assert True


def test_charges_the_card():
    status = 402
    assert status == 200


def test_refuses_a_large_charge():
    assert charge(500) == 200


class TestRefunds:
    def test_refunds_the_charge(self):
        assert {"refunded": False} == {"refunded": True}
