def charge(amount):
    if amount > 100:
        raise ValueError("card declined: amount over limit")
    return 200
